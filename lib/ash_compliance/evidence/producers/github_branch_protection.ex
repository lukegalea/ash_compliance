defmodule AshCompliance.Evidence.Producers.GithubBranchProtection do
  @moduledoc """
  Change-management evidence (CC8.1) from the forge's own settings: whether the default
  branch of each declared repository requires a reviewed pull request, requires status
  checks, and refuses force pushes and deletion.

  The control file's CC8.1 row says CI gates every change, and that review before merge
  "is a repository setting, not code here". This producer reads that setting through the
  GitHub REST API, so the row can be evidenced rather than asserted. The host's scheduled sweep runs it and records what it saw, and the control file's CC8.1
  row names this module as the row's evidence producer.

  ## What it reads

  For each repository: `GET /repos/{repo}` (the default branch), `GET
  /repos/{repo}/rules/branches/{branch}` (the rules every ruleset applies to that branch),
  `GET` of each ruleset those rules come from (`/repos/{repo}/rulesets/{id}`, or
  `/orgs/{org}/rulesets/{id}` for an organisation ruleset) for its `bypass_actors`, and
  `GET /repos/{repo}/branches/{branch}/protection` (classic branch protection; `404`
  means none). A check passes when either mechanism enforces it, and a mechanism that
  someone can bypass does not enforce it (next section):

  | Check | Ruleset rule | Classic protection |
  |---|---|---|
  | `review_required` | `pull_request` with `required_approving_review_count >= :min_approvals` | `required_pull_request_reviews.required_approving_review_count >= :min_approvals` |
  | `status_checks_required` | `required_status_checks` with at least one check | `required_status_checks` with a context or check |
  | `force_push_blocked` | `non_fast_forward` | `allow_force_pushes.enabled == false` |
  | `deletion_blocked` | `deletion` | `allow_deletions.enabled == false` |

  ## Bypass

  `/rules/branches` lists the rules that apply to a branch, not who may ignore them. A rule
  counts as enforced only when no actor of its ruleset can bypass it:

    * a ruleset's `bypass_actors` entry with `bypass_mode` `always` (or `exempt`) lets that
      actor push past the rule, so the rule is **not enforced**. An entry with mode
      `pull_request` lets the actor bypass only inside a pull request, so the rule still
      counts. A ruleset whose `enforcement` is present and not `active` enforces nothing.
    * classic protection with `enforce_admins` off does not apply to administrators, so none
      of its settings count, and one that lets users, teams or apps bypass pull request
      reviews (`bypass_pull_request_allowances`) does not enforce `review_required`.

  A failed check says which bypass it is, for example "the pull_request rule of ruleset 7
  can be bypassed always by RepositoryRole 5". Anything this producer cannot read or parse
  (a ruleset whose `bypass_actors` is missing, as a token without administration access
  sees it, an unknown `bypass_mode`, a rule that names no ruleset, an unreadable ruleset)
  fails the whole collection: bypass unknown is never read as bypass absent, so nothing is
  recorded and the criterion stays unknown. It needs a token that can read the repository's
  administration settings.

  ## A repository with one maintainer: `min_approvals: 0` and its compensating control

  A forge does not let an author approve their own pull request, so `review_required` can
  never pass where one person is the only maintainer. Such a deployment sets
  `min_approvals: 0`, and must then declare the compensating control it relies on instead:

      min_approvals: 0,
      compensating_control: %{
        reason: "One maintainer: CI must pass before merge, no force pushes, ...",
        controls: ["status_checks_required", "force_push_blocked"],
        review_by: ~D[2027-03-04]
      }

  `min_approvals: 0` without one is refused (`{:error, {:invalid_config, _}}`, nothing is
  recorded), and so is a compensating control with any other `min_approvals`. `reason` is
  the written reason, `controls` the checks of this producer the compensation rests on
  (each must be enforced on the same branch), `review_by` the date by which the deployment
  reviews the decision.

  `review_required` is then still a **failure**: no approving review is required, and
  nothing turns that into a pass. Its detail says whether the compensation holds: every
  named control enforced (a control a ruleset actor can bypass is not enforced, and the
  detail names the bypass) and `review_by` not past. It says "does not hold" otherwise,
  naming what is missing. A compensation that rests on a bypassable rule never reads
  "Compensated by". The runner files its usual open finding, so the criterion reads
  unknown. It reads *compensated* only through ash_compliance's waiver for the criterion's
  freshness rule (`AshCompliance.Ownership.Freshness.rule_id("CC8.1")`): a
  `PolicyOverride` of kind `:waive` with the reason, its `compensating_controls`, an
  approver who is not its requester, and an expiry at most 90 days out. While the waiver is
  in force the criterion is unknown and silenced by it; when it expires, the finding comes
  back. Approve such a waiver only while the detail says the compensation holds and
  `review_required` is the only failed check: the waiver silences the whole criterion.

  ## Configuration

    * `:operations` (required): the module declaring the GitHub reads (`AshOperations`
      extensions with `AshOperationsGithub.Api`); every read goes through its code interfaces.
    * `:repositories` (required): `["owner/name", ...]`; each is the scope `"github:owner/name"`.
    * `:min_approvals` (default 1) and `:compensating_control`: above.

  The forge itself is reached only through the host's declared operations (the module
  `:operations` names); its base URL and token are the transport's runtime configuration,
  never a parameter of an operation.

  A repository that cannot be read (no access, not found, rate limited, a network error)
  is a provider error, not a failure of the sweep: its scope records one `:unknown` check
  the runner drops, so the criterion reads unknown and the usual finding opens, and every
  other repository still records. Anything it cannot read *or parse* (a ruleset whose
  `bypass_actors` is missing, as a token without administration access sees it, an unknown
  `bypass_mode`, a rule that names no ruleset) fails the whole collection: bypass unknown
  is never read as bypass absent, so nothing is recorded and the criterion stays unknown.
  It needs a token that can read the repository's administration settings.
  """

  @behaviour AshCompliance.Evidence.Producer

  @criterion "CC8.1"

  @impl true
  def producer, do: "module:#{inspect(__MODULE__)}"

  @impl true
  def evidence_controls, do: [@criterion]

  @impl true
  def scope?(scope, config),
    do: scope in Enum.map(Keyword.get(config, :repositories, []), &"github:#{&1}")

  @impl true
  def collect(config) do
    with {:ok, repos} <- repositories(config),
         {:ok, review} <- review_rule(config) do
      now = Keyword.get_lazy(config, :now, &DateTime.utc_now/0)

      repos
      |> Enum.reduce_while({:ok, []}, &read_repository(&1, &2, review, config, now))
      |> case do
        {:ok, results} -> {:ok, Enum.reverse(results)}
        error -> error
      end
    end
  end

  defp repositories(config) do
    case Keyword.get(config, :repositories, []) do
      [] -> {:error, :no_repositories_configured}
      repos -> {:ok, repos}
    end
  end

  @compensable ~w(status_checks_required force_push_blocked deletion_blocked)

  # What review_required asks for: `{:approvals, n}` with n >= 1, or `{:compensated, cc}`
  # for min_approvals 0 with a declared compensating control. Anything else is refused.
  defp review_rule(config) do
    case {Keyword.get(config, :min_approvals, 1), Keyword.get(config, :compensating_control)} do
      {min, nil} when is_integer(min) and min >= 1 ->
        {:ok, {:approvals, min}}

      {0, nil} ->
        invalid("min_approvals 0 needs a compensating_control (reason, controls, review_by)")

      {0, control} ->
        compensating_control(control)

      {min, nil} ->
        invalid("min_approvals must be a non-negative integer, got #{inspect(min)}")

      {_min, _control} ->
        invalid("a compensating_control is only for min_approvals 0")
    end
  end

  defp compensating_control(%{reason: reason, controls: controls, review_by: %Date{} = by})
       when is_binary(reason) and is_list(controls) do
    cond do
      String.trim(reason) == "" ->
        invalid("the compensating_control's reason is blank")

      controls == [] or Enum.any?(controls, &(&1 not in @compensable)) ->
        invalid(
          "the compensating_control's controls must be one or more of " <>
            Enum.join(@compensable, ", ")
        )

      true ->
        {:ok, {:compensated, %{reason: String.trim(reason), controls: controls, review_by: by}}}
    end
  end

  defp compensating_control(other),
    do:
      invalid(
        "a compensating_control is %{reason: text, controls: [check], review_by: date}, " <>
          "got #{inspect(other)}"
      )

  defp invalid(why), do: {:error, {:invalid_config, why}}

  # A repository the forge will not answer about is a provider error, never a failure of
  # the sweep: its scope records one `:unknown` check (the runner drops it, so the
  # criterion reads unknown and the usual finding opens) and every other repository
  # still records. Anything that cannot be *parsed* still fails the whole collection:
  # bypass unknown is never read as bypass absent.
  defp read_repository(repo, {:ok, acc}, review, config, now) do
    case repository(repo, review, config, now) do
      {:ok, result} ->
        {:cont, {:ok, [result | acc]}}

      {:error, {:provider, error}} ->
        {:cont, {:ok, [unreadable(repo, error, now) | acc]}}

      {:error, error} ->
        {:halt, {:error, {repo, error}}}
    end
  end

  defp read_repository(_repo, error, _review, _config, _now), do: error

  defp unreadable(repo, error, now) do
    reason = AshOperations.Error.reason(error) || :unknown

    detail =
      case error do
        %{reason: :rate_limited, retry_after_ms: ms} when is_integer(ms) ->
          "rate limited by the forge; the sweep retries after #{ms}ms"

        %{reason: :not_configured} ->
          "the forge is not configured (no token)"

        %{reason: reason} ->
          "the forge could not be read (#{reason})"
      end

    %{
      scope: "github:#{repo}",
      collected_at: now,
      source: %{tool: "github-api", repository: repo, error: reason},
      checks: [
        %{
          id: "repository_read",
          status: :unknown,
          criteria: [@criterion],
          resource: repo,
          detail: detail
        }
      ]
    }
  end

  # One declared operation through its code interface. Every failure is the typed
  # `AshOperations.Error`, wrapped as `{:provider, error}`: no status is parsed here,
  # and a `401`/`403`/`404`/`5xx` is the transport's classification.
  # Trusted machinery, like the runner that records what it saw: no authorization of the
  # gateway's own, and the live execution context the operations extension requires
  # before anything is sent.
  @op_opts [authorize?: false, context: %{execution_context: :live}]

  defp op(config, operation, args) do
    case Keyword.fetch(config, :operations) do
      {:ok, operations} ->
        case apply(operations, operation, [args, @op_opts]) do
          {:ok, body} ->
            {:ok, body}

          {:error, error} ->
            {:error, {:provider, AshOperations.Error.unwrap(error)}}
        end

      :error ->
        {:error, {:invalid_config, "operations: the module declaring the GitHub reads"}}
    end
  end

  defp repository(repo, review, config, now) do
    with {:ok, owner, name} <- split(repo),
         {:ok, %{"default_branch" => branch}} when is_binary(branch) <-
           op(config, :get_repository, %{owner: owner, repo: name}),
         {:ok, rules} when is_list(rules) <-
           op(config, :list_branch_rules, %{owner: owner, repo: name, branch: branch}),
         {:ok, classic} <- branch_protection(config, owner, name, branch),
         {:ok, rules} <- annotate_bypass(owner, name, rules, config),
         {:ok, classic} <- classic_protection(classic) do
      {:ok,
       %{
         scope: "github:#{repo}",
         collected_at: now,
         source: %{tool: "github-api", repository: repo, branch: branch},
         checks: checks(repo, branch, rules, classic, review, now)
       }}
    else
      {:error, {:provider, _error}} = error ->
        error

      {:ok, unexpected} ->
        {:error, {:unexpected_response, shape(unexpected)}}

      {:error, error} ->
        {:error, error}
    end
  end

  defp split(repo) do
    case String.split(repo, "/", parts: 2) do
      [owner, name] when owner != "" and name != "" -> {:ok, owner, name}
      _ -> {:error, {:invalid_repository, repo}}
    end
  end

  # Classic branch protection: `{:ok, nil}` when there is none — a `404` is the typed
  # `:not_found`, not a status the producer parses.
  defp branch_protection(config, owner, name, branch) do
    case op(config, :get_branch_protection, %{owner: owner, repo: name, branch: branch}) do
      {:ok, body} -> {:ok, body}
      {:error, {:provider, %{reason: :not_found}}} -> {:ok, nil}
      error -> error
    end
  end

  # Each rule gains "bypassed_by": the actors of its ruleset that can bypass it always, or
  # why its ruleset is not enforcing. [] means no one can. A rule that cannot be traced to a
  # readable ruleset with a readable bypass list fails the collection (fail closed).
  defp annotate_bypass(owner, name, rules, config) do
    with {:ok, calls} <- ruleset_calls(owner, name, rules),
         {:ok, bypass} <- read_rulesets(config, calls) do
      {:ok,
       for {rule, call} <- Enum.zip(rules, calls) do
         Map.put(rule, "bypassed_by", Map.fetch!(bypass, call))
       end}
    end
  end

  defp ruleset_calls(owner, name, rules) do
    rules
    |> Enum.reduce_while({:ok, []}, fn rule, {:ok, acc} ->
      case ruleset_call(owner, name, rule) do
        {:ok, call} -> {:cont, {:ok, [call | acc]}}
        :error -> {:halt, {:error, {:unreadable_bypass, {:rule_without_ruleset, shape(rule)}}}}
      end
    end)
    |> case do
      {:ok, calls} -> {:ok, Enum.reverse(calls)}
      error -> error
    end
  end

  defp ruleset_call(owner, name, %{"ruleset_id" => id, "ruleset_source_type" => "Repository"})
       when is_integer(id) do
    {:ok,
     {"/repos/#{owner}/#{name}/rulesets/#{id}", :get_repository_ruleset,
      %{owner: owner, repo: name, ruleset_id: id}}}
  end

  defp ruleset_call(_owner, _name, %{
         "ruleset_id" => id,
         "ruleset_source_type" => "Organization",
         "ruleset_source" => org
       })
       when is_integer(id) and is_binary(org) and org != "" do
    if String.contains?(org, "/"),
      do: :error,
      else:
        {:ok,
         {"/orgs/#{org}/rulesets/#{id}", :get_organization_ruleset, %{org: org, ruleset_id: id}}}
  end

  defp ruleset_call(_owner, _name, _rule), do: :error

  defp read_rulesets(config, calls) do
    calls
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, %{}}, fn call, {:ok, acc} ->
      with {:ok, body} <- op(config, elem(call, 1), elem(call, 2)),
           {:ok, bypass} <- bypass_actors(body) do
        {:cont, {:ok, Map.put(acc, call, bypass)}}
      else
        {:error, {:provider, _error}} = error ->
          {:halt, error}

        {:error, error} ->
          {:halt, {:error, {:unreadable_bypass, elem(call, 0), error}}}
      end
    end)
  end

  @bypassing_modes ~w(always exempt)

  defp bypass_actors(%{"bypass_actors" => actors} = ruleset) when is_list(actors) do
    with {:ok, bypassing} <- bypassing_actors(actors) do
      case ruleset["enforcement"] do
        nil -> {:error, :unparseable_enforcement}
        "active" -> {:ok, bypassing}
        other when is_binary(other) -> {:ok, ["a ruleset whose enforcement is #{other}"]}
        _ -> {:error, :unparseable_enforcement}
      end
    end
  end

  defp bypass_actors(%{} = ruleset),
    do: {:error, {:no_bypass_actors, ruleset |> Map.keys() |> Enum.take(5)}}

  defp bypass_actors(other), do: {:error, {:unexpected_response, shape(other)}}

  defp bypassing_actors(actors) do
    Enum.reduce_while(actors, {:ok, []}, fn
      %{"bypass_mode" => mode} = actor, {:ok, acc} when mode in @bypassing_modes ->
        {:cont, {:ok, [describe(actor, mode) | acc]}}

      %{"bypass_mode" => "pull_request"}, acc ->
        {:cont, acc}

      other, _acc ->
        {:halt, {:error, {:unparseable_bypass_actor, shape(other)}}}
    end)
    |> case do
      {:ok, bypassing} -> {:ok, Enum.reverse(bypassing)}
      error -> error
    end
  end

  defp describe(actor, mode) do
    who = Enum.join(Enum.reject([actor["actor_type"], actor["actor_id"]], &is_nil/1), " ")
    "#{if who == "", do: "an actor", else: who} (#{mode})"
  end

  # Classic protection: `nil` when there is none, else the response with `:applies_to_admins`
  # and `:review_bypass` settled. Unreadable enforce_admins fails closed.
  defp classic_protection(nil), do: {:ok, nil}

  defp classic_protection(%{} = classic) do
    case get_in(classic, ["enforce_admins", "enabled"]) do
      admins when is_boolean(admins) ->
        reviews = classic["required_pull_request_reviews"]

        {:ok,
         %{
           settings: classic,
           applies_to_admins: admins,
           review_bypass: review_bypass?(reviews)
         }}

      _ ->
        {:error, {:unreadable_bypass, :enforce_admins}}
    end
  end

  defp classic_protection(other), do: {:error, {:unexpected_response, shape(other)}}

  defp review_bypass?(%{"bypass_pull_request_allowances" => allowances}) when is_map(allowances),
    do: Enum.any?(~w(users teams apps), &(List.wrap(allowances[&1]) != []))

  defp review_bypass?(_), do: false

  defp shape(body) when is_map(body), do: body |> Map.keys() |> Enum.take(5)
  defp shape(body), do: inspect(body, limit: 5)

  # One check per control. Each is judged twice: against every rule and classic setting the
  # forge lists, and against only those no one can bypass. It passes on the second; failing
  # on the second while passing on the first is a bypass, and the detail names it.
  defp checks(repo, branch, rules, classic, review, now) do
    resource = "#{repo}@#{branch}"

    others =
      for {id, types, what, pass?} <- [
            {"status_checks_required", ["required_status_checks"],
             "required status checks before merge", &status_checks?/2},
            {"force_push_blocked", ["non_fast_forward"], "force pushes refused",
             &(rule?(&1, "non_fast_forward") or disabled?(&2, "allow_force_pushes"))},
            {"deletion_blocked", ["deletion"], "branch deletion refused",
             &(rule?(&1, "deletion") or disabled?(&2, "allow_deletions"))}
          ] do
        judge(id, resource, what, types, rules, classic, pass?)
      end

    [review_check(review, resource, rules, classic, others, now) | Enum.map(others, &elem(&1, 0))]
  end

  defp review_check({:approvals, min}, resource, rules, classic, _others, _now) do
    {check, _note} =
      judge(
        "review_required",
        resource,
        "a pull request with at least #{min} approving review(s) before merge",
        ["pull_request"],
        rules,
        classic,
        &review?(&1, &2, min),
        review_bypass?: true
      )

    check
  end

  # min_approvals 0: no approving review is required, so the check fails, and its detail
  # says whether the declared compensating control holds on this branch today. A control a
  # ruleset actor or an administrator can bypass is not enforced, and the detail says so.
  defp review_check({:compensated, control}, resource, _rules, _classic, others, now) do
    missing =
      for {%{id: id, status: :fail}, note} <- others, id in control.controls, do: {id, note}

    holds =
      cond do
        Date.compare(control.review_by, DateTime.to_date(now)) == :lt ->
          "The compensating control does not hold: its review was due on " <>
            "#{Date.to_iso8601(control.review_by)}."

        missing != [] ->
          "The compensating control does not hold: " <>
            Enum.map_join(missing, ", ", &elem(&1, 0)) <>
            " not enforced" <> bypass_suffix(missing) <> "."

        true ->
          "Compensated by #{Enum.join(control.controls, ", ")} (enforced): " <>
            "#{control.reason} Review by #{Date.to_iso8601(control.review_by)}."
      end

    Map.put(
      %{
        plain_check("review_required", resource, false, "an approving review before merge")
        | detail: "no approving review is required (min_approvals 0). " <> holds
      },
      :compensation,
      %{
        checks: control.controls,
        review_by: control.review_by,
        reason: control.reason
      }
    )
  end

  defp bypass_suffix(missing) do
    case for {id, note} <- missing, note != nil, do: "#{id}: #{note}" do
      [] -> ""
      notes -> " (" <> Enum.join(notes, "; ") <> ")"
    end
  end

  # `{check, bypass_note}`: the note is nil unless a bypass is why the check fails.
  defp judge(id, resource, what, types, rules, classic, pass?, opts \\ []) do
    enforced_rules = Enum.filter(rules, &(&1["bypassed_by"] == []))
    {settings, admins?, review_bypass?} = classic_view(classic)

    enforced_classic =
      cond do
        settings == %{} ->
          %{}

        not admins? ->
          %{}

        opts[:review_bypass?] && review_bypass? ->
          Map.delete(settings, "required_pull_request_reviews")

        true ->
          settings
      end

    cond do
      pass?.(enforced_rules, enforced_classic) ->
        {plain_check(id, resource, true, what), nil}

      pass?.(rules, settings) ->
        note = bypass_note(rules, types, settings, admins?, review_bypass?, opts, pass?)
        {%{plain_check(id, resource, false, what) | detail: "not enforced: " <> note}, note}

      true ->
        {plain_check(id, resource, false, what), nil}
    end
  end

  defp classic_view(nil), do: {%{}, true, false}

  defp classic_view(%{settings: settings, applies_to_admins: admins, review_bypass: bypass}),
    do: {settings, admins, bypass}

  defp bypass_note(rules, types, settings, admins?, review_bypass?, opts, pass?) do
    ruleset =
      for %{"type" => type, "bypassed_by" => actors} = rule <- rules,
          type in types,
          actors != [] do
        "the #{type} rule of ruleset #{rule["ruleset_id"]} can be bypassed by " <>
          Enum.join(actors, ", ")
      end

    classic =
      cond do
        settings == %{} or not pass?.([], settings) ->
          []

        not admins? ->
          ["classic branch protection does not apply to administrators (enforce_admins is off)"]

        opts[:review_bypass?] && review_bypass? ->
          ["classic branch protection lets users, teams or apps bypass pull request reviews"]

        true ->
          []
      end

    Enum.join(Enum.uniq(ruleset ++ classic), "; ")
  end

  defp plain_check(id, resource, pass?, what) do
    %{
      id: id,
      status: if(pass?, do: :pass, else: :fail),
      criteria: [@criterion],
      title: what,
      resource: resource,
      detail: if(pass?, do: "enforced", else: "not enforced")
    }
  end

  defp review?(rules, classic, min) do
    ruleset =
      Enum.any?(rules, fn rule ->
        rule["type"] == "pull_request" and
          count(get_in(rule, ["parameters", "required_approving_review_count"])) >= min
      end)

    ruleset or
      count(get_in(classic, ["required_pull_request_reviews", "required_approving_review_count"])) >=
        min
  end

  defp status_checks?(rules, classic) do
    ruleset =
      Enum.any?(rules, fn rule ->
        rule["type"] == "required_status_checks" and
          List.wrap(get_in(rule, ["parameters", "required_status_checks"])) != []
      end)

    required = Map.get(classic, "required_status_checks") || %{}

    ruleset or List.wrap(required["contexts"]) != [] or List.wrap(required["checks"]) != []
  end

  defp rule?(rules, type), do: Enum.any?(rules, &(&1["type"] == type))

  defp disabled?(classic, key), do: get_in(classic, [key, "enabled"]) == false

  defp count(n) when is_integer(n), do: n
  defp count(_), do: 0
end
