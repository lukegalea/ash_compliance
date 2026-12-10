defmodule AshCompliance.Evidence.Producers.GithubBranchProtectionTest do
  @moduledoc """
  What the repository-settings producer reads from the forge's declared
  operations (`AshCompliance.Test.GithubOps`, scripted per case), with every
  source recorded as a fixture under
  `test/fixtures/ash_compliance/evidence/github/`. No forge is called. The
  accounts and repositories are fictional.

  Runs `async: false`: the route table the scripted operations answer from is
  per-node, like the transport configuration it stands in for.
  """

  use ExUnit.Case, async: false

  alias AshCompliance.Evidence.Producers.GithubBranchProtection, as: RepositorySettings
  alias AshOperations.Http

  @fixtures "test/fixtures/ash_compliance/evidence"
  @ops AshCompliance.Test.GithubOps

  defp by_scope(results), do: Map.new(results, &{&1.scope, &1})
  defp ids(checks, status), do: for(%{status: ^status, id: id} <- checks, do: id) |> Enum.sort()

  @github_routes %{
    "/repos/example-agency/site" => {200, "repo_site"},
    "/repos/example-agency/site/rules/branches/main" => {200, "rules_site"},
    "/repos/example-agency/site/rulesets/101" => {200, "ruleset_site"},
    "/repos/example-agency/site/branches/main/protection" => {404, "protection_404"},
    "/repos/example-agency/handbook" => {200, "repo_handbook"},
    "/repos/example-agency/handbook/rules/branches/trunk" => {200, "rules_handbook"},
    "/repos/example-agency/handbook/branches/trunk/protection" => {200, "protection_handbook"}
  }

  defp routes(overrides \\ %{}) do
    table =
      Map.merge(@github_routes, overrides)
      |> Map.new(fn {path, what} -> {path, serve(what)} end)

    Application.put_env(:ash_compliance_test, :github_routes, table)
  end

  defp serve({status, fixture}) when is_integer(status) and status == 200 and is_binary(fixture),
    do: {:ok, Jason.decode!(File.read!("#{@fixtures}/github/#{fixture}.json"))}

  defp serve({status, fixture}) when is_integer(status) and is_binary(fixture),
    do: {:error, %{reason: Http.status_reason(status)}}

  defp serve({:raw, body}) when is_binary(body), do: {:ok, Jason.decode!(body)}

  defp serve({:error, attrs}) when is_map(attrs), do: {:error, attrs}

  defp serve(reason) when is_atom(reason), do: {:error, %{reason: reason}}

  defp config(repos, overrides \\ %{}) do
    routes(overrides)

    [operations: @ops, repositories: repos, now: ~U[2026-12-03 06:00:00Z]]
  end

  defp check(result, id), do: Enum.find(result.checks, &(&1.id == id))

  defp site(overrides, extra \\ []) do
    {:ok, [site]} =
      RepositorySettings.collect(config(["example-agency/site"], overrides) ++ extra)

    site
  end

  test "reads rulesets and classic protection for each repository's default branch" do
    assert {:ok, [site, handbook]} =
             RepositorySettings.collect(
               config(["example-agency/site", "example-agency/handbook"])
             )

    assert site.scope == "github:example-agency/site"
    assert site.collected_at == ~U[2026-12-03 06:00:00Z]
    assert ids(site.checks, :fail) == []

    assert ids(site.checks, :pass) ==
             ~w(deletion_blocked force_push_blocked review_required status_checks_required)

    assert Enum.all?(
             site.checks,
             &(&1.criteria == ["CC8.1"] and &1.resource == "example-agency/site@main")
           )

    # Classic protection with no reviews, no checks and force pushes allowed. It refuses
    # deletion, but enforce_admins is off, so an administrator can still delete the branch:
    # nothing passes.
    assert ids(handbook.checks, :pass) == []

    assert ids(handbook.checks, :fail) ==
             ~w(deletion_blocked force_push_blocked review_required status_checks_required)

    assert check(handbook, "deletion_blocked").detail ==
             "not enforced: classic branch protection does not apply to administrators " <>
               "(enforce_admins is off)"

    assert_received {:github, "/repos/example-agency/site"}
  end

  test "a repository the forge refuses is one unknown scope, and the sweep does not fail" do
    assert {:ok, results} =
             RepositorySettings.collect(config(["example-agency/site", "example-agency/private"]))

    # The forge answers the private repository 403: typed `:forbidden`, recorded unknown.
    private = by_scope(results)["github:example-agency/private"]
    assert ids(private.checks, :pass) == []
    assert ids(private.checks, :fail) == []
    assert [%{id: "repository_read", status: :unknown, criteria: ["CC8.1"]}] = private.checks

    assert private.checks |> hd() |> Map.fetch!(:detail) ==
             "the forge could not be read (forbidden)"

    # The healthy repository still records: the sweep is never failed by one provider.
    site = by_scope(results)["github:example-agency/site"]

    assert ids(site.checks, :pass) ==
             ~w(deletion_blocked force_push_blocked review_required status_checks_required)
  end

  test "one typed error per status class drives the producer to unknown" do
    for {status, reason} <- [
          {401, :unauthorized},
          {403, :forbidden},
          {404, :not_found},
          {500, :server_error}
        ] do
      overrides =
        Map.new(
          ["/repos/example-agency/site", "/repos/example-agency/site/rules/branches/main"],
          &{&1, {status, "protection_404"}}
        )

      assert {:ok, [result]} =
               RepositorySettings.collect(config(["example-agency/site"], overrides))

      assert [
               %{status: :unknown, detail: "the forge could not be read (" <> reason_end} = check
             ] =
               result.checks

      assert reason_end == "#{reason})"
      assert check.criteria == ["CC8.1"]
      assert result.source.error == reason
    end
  end

  test "a repository not found records unknown, and a missing classic protection does not" do
    # `404` on the repository itself is `:not_found` and unknown.
    assert {:ok, [gone]} =
             RepositorySettings.collect(
               config(["example-agency/site"], %{
                 "/repos/example-agency/site" => {404, "protection_404"}
               })
             )

    assert hd(gone.checks).status == :unknown

    # `404` on classic branch protection is "there is none": the site still judges.
    assert {:ok, [site]} = RepositorySettings.collect(config(["example-agency/site"]))

    assert ids(site.checks, :pass) ==
             ~w(deletion_blocked force_push_blocked review_required status_checks_required)
  end

  test "a rate-limited sweep schedules its retry without failing" do
    # Retry-After 120s: beyond `max_delay_ms`, so the transport refuses to sleep and
    # fails with `retry_after_ms` — the next scheduled sweep is the retry.
    assert {:ok, [result]} =
             RepositorySettings.collect(
               config(["example-agency/site"], %{
                 "/repos/example-agency/site" =>
                   {:error, %{reason: :rate_limited, retry_after_ms: 120_000}}
               })
             )

    check = hd(result.checks)

    assert check.status == :unknown
    assert check.detail == "rate limited by the forge; the sweep retries after 120000ms"
    assert check.criteria == ["CC8.1"]
  end

  test "without :operations the collection is refused, and nothing is read" do
    assert {:error, {"example-agency/site", {:invalid_config, why}}} =
             RepositorySettings.collect(
               repositories: ["example-agency/site"],
               now: ~U[2026-12-03 06:00:00Z]
             )

    assert why == "operations: the module declaring the GitHub reads"
    refute_received {:github, _}
  end

  @compensation %{
    reason: "One maintainer: CI must pass before merge and force pushes are refused.",
    controls: ["status_checks_required", "force_push_blocked"],
    review_by: ~D[2027-03-01]
  }

  @site_rules "/repos/example-agency/site/rules/branches/main"
  @site_ruleset "/repos/example-agency/site/rulesets/101"
  @site_protection "/repos/example-agency/site/branches/main/protection"

  test "bypass: a ruleset with no bypass actors enforces its rules" do
    site = site(%{@site_ruleset => {200, "ruleset_site"}})
    assert ids(site.checks, :fail) == []
    assert_received {:github, @site_ruleset}
  end

  test "bypass: a ruleset body without an enforcement key fails the collection" do
    assert {:error,
            {"example-agency/site", {:unreadable_bypass, @site_ruleset, :unparseable_enforcement}}} =
             RepositorySettings.collect(
               config(["example-agency/site"], %{
                 @site_ruleset => {200, "ruleset_site_no_enforcement"}
               })
             )
  end

  test "bypass: a bypass actor with mode always means the rules it covers are not enforced" do
    site = site(%{@site_ruleset => {200, "ruleset_site_bypass_always"}})

    assert ids(site.checks, :pass) == []

    assert ids(site.checks, :fail) ==
             ~w(deletion_blocked force_push_blocked review_required status_checks_required)

    detail = check(site, "review_required").detail

    assert detail ==
             "not enforced: the pull_request rule of ruleset 101 can be bypassed by " <>
               "RepositoryRole 5 (always)"
  end

  test "bypass: a bypass actor limited to pull requests leaves the rules enforced" do
    site = site(%{@site_ruleset => {200, "ruleset_site_bypass_pull_request"}})
    assert ids(site.checks, :fail) == []
  end

  test "bypass: a bypass list that is missing or unparseable is an error, never enforced" do
    for {response, why} <- [
          {{200, "ruleset_site_no_bypass_key"}, :unreadable_bypass},
          {{200, "ruleset_site_bypass_unknown_mode"}, :unreadable_bypass},
          {{200, "rules_site"}, :unreadable_bypass}
        ] do
      config = config(["example-agency/site"], %{@site_ruleset => response})

      assert {:error, {"example-agency/site", {^why, @site_ruleset, _}}} =
               RepositorySettings.collect(config)
    end
  end

  test "bypass: a forge error on a ruleset is one unknown scope, never an enforced read" do
    for status <- [403, 404, 500] do
      config = config(["example-agency/site"], %{@site_ruleset => {status, "protection_404"}})

      assert {:ok, [result]} = RepositorySettings.collect(config)
      assert [%{id: "repository_read", status: :unknown}] = result.checks
    end
  end

  test "bypass: a rule that names no readable ruleset is an error" do
    rule = ~s([{"type": "deletion"}])

    config = config(["example-agency/site"], %{@site_rules => {:raw, rule}})

    assert {:error, {"example-agency/site", {:unreadable_bypass, {:rule_without_ruleset, _}}}} =
             RepositorySettings.collect(config)
  end

  test "bypass: classic protection with enforce_admins off does not enforce anything" do
    site =
      site(%{
        @site_rules => {200, "rules_site_empty"},
        @site_protection => {200, "protection_site_admins_exempt"}
      })

    assert ids(site.checks, :pass) == []

    assert check(site, "review_required").detail ==
             "not enforced: classic branch protection does not apply to administrators " <>
               "(enforce_admins is off)"
  end

  test "bypass: classic protection with enforce_admins on enforces its settings" do
    site =
      site(%{
        @site_rules => {200, "rules_site_empty"},
        @site_protection => {200, "protection_site_admins_enforced"}
      })

    assert ids(site.checks, :fail) == []
  end

  test "bypass: classic protection whose enforce_admins cannot be read is an error" do
    config =
      config(["example-agency/site"], %{
        @site_rules => {200, "rules_site_empty"},
        @site_protection => {200, "protection_site_no_enforce_admins"}
      })

    assert {:error, {"example-agency/site", {:unreadable_bypass, :enforce_admins}}} =
             RepositorySettings.collect(config)
  end

  test "bypass: classic review bypass allowances mean review_required is not enforced" do
    site =
      site(%{
        @site_rules => {200, "rules_site_empty"},
        @site_protection => {200, "protection_site_review_bypass"}
      })

    assert ids(site.checks, :fail) == ["review_required"]
    assert check(site, "review_required").detail =~ "bypass pull request reviews"
  end

  test "bypass: a compensating control that rests on a bypassable rule never reads Compensated by" do
    site =
      site(
        %{@site_ruleset => {200, "ruleset_site_bypass_always"}},
        min_approvals: 0,
        compensating_control: @compensation
      )

    detail = check(site, "review_required").detail

    assert detail =~
             "The compensating control does not hold: status_checks_required, " <>
               "force_push_blocked not enforced"

    assert detail =~
             "the required_status_checks rule of ruleset 101 can be bypassed by RepositoryRole 5 (always)"

    assert detail =~
             "the non_fast_forward rule of ruleset 101 can be bypassed by RepositoryRole 5 (always)"

    refute detail =~ "Compensated by"
  end

  test "bypass: a compensating control on rules no one can bypass still reads Compensated by" do
    site =
      site(
        %{@site_ruleset => {200, "ruleset_site_bypass_pull_request"}},
        min_approvals: 0,
        compensating_control: @compensation
      )

    assert check(site, "review_required").detail =~ "Compensated by status_checks_required"
  end

  test "min_approvals 0 declares the compensation on the review_required check" do
    site =
      site(
        %{},
        min_approvals: 0,
        compensating_control: %{
          reason: "One maintainer: CI gates every change.",
          controls: ["status_checks_required", "force_push_blocked"],
          review_by: ~D[2027-03-01]
        }
      )

    review = check(site, "review_required")

    assert review.status == :fail

    assert review.compensation == %{
             checks: ["status_checks_required", "force_push_blocked"],
             review_by: ~D[2027-03-01],
             reason: "One maintainer: CI gates every change."
           }
  end

  defp review(result), do: Enum.find(result.checks, &(&1.id == "review_required"))

  test "min_approvals 0 keeps review_required a failure and says whether the compensation holds" do
    config =
      config(["example-agency/site", "example-agency/handbook"]) ++
        [min_approvals: 0, compensating_control: @compensation]

    assert {:ok, [site, handbook]} = RepositorySettings.collect(config)

    # Nothing requires an approval, so the check fails even where a review rule exists.
    assert review(site).status == :fail
    assert review(site).detail =~ "no approving review is required (min_approvals 0)"

    assert review(site).detail =~
             "Compensated by status_checks_required, force_push_blocked (enforced): " <>
               "One maintainer: CI must pass before merge and force pushes are refused. " <>
               "Review by 2027-03-01."

    assert ids(site.checks, :pass) ==
             ~w(deletion_blocked force_push_blocked status_checks_required)

    # The handbook allows force pushes and requires no checks: the compensation it
    # declares rests on controls that are not enforced.
    assert review(handbook).status == :fail

    assert review(handbook).detail =~
             "does not hold: status_checks_required, force_push_blocked not enforced"

    # Past its review date the compensation no longer holds, enforced or not.
    late = Keyword.put(config, :now, ~U[2027-03-02 00:00:00Z])
    assert {:ok, [site | _]} = RepositorySettings.collect(late)
    assert review(site).detail =~ "does not hold: its review was due on 2027-03-01"
  end

  test "min_approvals 0 needs a written compensating control, and only it may carry one" do
    repos = config(["example-agency/site"])
    refused = &RepositorySettings.collect(repos ++ &1)

    assert {:error, {:invalid_config, why}} = refused.(min_approvals: 0)
    assert why =~ "needs a compensating_control"

    for bad <- [
          %{@compensation | reason: "  "},
          %{@compensation | controls: []},
          %{@compensation | controls: ["review_required"]},
          Map.delete(@compensation, :review_by),
          %{@compensation | review_by: "2027-03-01"}
        ] do
      assert {:error, {:invalid_config, _}} =
               refused.(min_approvals: 0, compensating_control: bad)
    end

    assert {:error, {:invalid_config, "a compensating_control is only for min_approvals 0"}} =
             refused.(min_approvals: 1, compensating_control: @compensation)

    assert {:error, {:invalid_config, _}} = refused.(min_approvals: -1)

    # Refused before any request: nothing is read, so nothing could be recorded.
    refute_received {:github, _}
  end

  test "a scope that is not owner/name is refused without a request" do
    routes()

    assert {:error, {"example-agency", {:invalid_repository, "example-agency"}}} =
             RepositorySettings.collect(
               operations: @ops,
               repositories: ["example-agency"],
               now: ~U[2026-12-03 06:00:00Z]
             )

    refute_received {:github, _}
  end
end
