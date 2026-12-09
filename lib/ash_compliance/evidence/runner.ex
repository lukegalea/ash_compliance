# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Evidence.Runner do
  @moduledoc """
  Turns what an `AshCompliance.Evidence.Producer` saw into evidence for one
  organization.

      AshCompliance.Evidence.Runner.run(MyApp.Evidence.CloudScanner, organization_id,
        config: [report: "/var/lib/scanner/latest.json"],
        production_scopes: ["aws:111122223333"]
      )

  For each scope the producer returns, and each criterion of the producer's
  `c:AshCompliance.Evidence.Producer.evidence_controls/0` that at least one of
  that scope's checks names, the runner records one artifact with
  `AshCompliance.Ownership.Evidence.record/4`: a JSON summary of every check for
  that criterion (id, status, title, resource, detail), the counts, the scope,
  its environment class and the source. The collector is the producer's name,
  the method `:test`, the subject `{"evidence_scope", scope}`, and the
  collection time the source's own observation time.

  ## Production is declared, never assumed

  A scope is production only when the caller lists it in `:production_scopes`
  and, for a producer that implements
  `c:AshCompliance.Evidence.Producer.scope?/2`, the producer owns it. Anything
  else (a sandbox account, a test fleet, a repository nobody declared, a scope
  that belongs to another producer) is recorded with
  `environment_class: :non_production`, which the freshness evaluator never
  counts. A non-production scope never opens or resolves a finding.

  ## A failed check is an open failure

  The artifact says the producer ran; it does not say the checks passed. So
  when a production scope has a failed check for a criterion, the runner also
  opens a `:noncompliant` finding at `{organization, criterion,
  "evidence_scope", scope}` naming the producer, with gap
  `"evidence_producer_check_failed"` (`AshCompliance.Evidence.Failure.open/2`).
  While it is open the freshness evaluator counts none of the producer's
  evidence for that criterion. A later run of the same scope whose checks for
  the criterion all pass resolves it.

  ## A failed check can declare a compensation

  A check the producer reports as `:fail` may carry a `:compensation`
  declaration: the other checks of the same criterion and scope it rests on
  (`:checks`), the date by which the decision is reviewed (`:review_by`), and
  optionally the written `:reason`. The runner evaluates the declaration itself
  and records the check with status `:compensated` only while every named check
  is a `:pass` in the same result and `review_by` has not passed. Nothing else
  compensates: a named check that failed, is skipped, is missing, is itself
  compensated, or cannot be read leaves the check failed.

  A compensated check is neither a pass nor a failure. It opens no finding, so
  the criterion's freshness can count the artifact, but the artifact says
  `:compensated` and the freshness evaluator reports the criterion as
  `:compensated`, never as evidenced. If the review date passes, or a later run
  no longer holds the compensation, the check is a failure again and the usual
  finding is opened.

  ## A declared production scope that does not report is a failure too

  A production scope the producer owns that has no result in a run (its
  credential was revoked, it was dropped from the tool's configuration, its
  report was not produced) opens the same finding, with gap
  `"evidence_producer_scope_missing"`, for every criterion the producer
  declares. Otherwise the scopes that still report would keep the criterion
  evidenced on their own. The finding is resolved when the scope reports again:
  by its checks, for the criteria they name, and for the rest by the scope
  having reported at all.

  ## Fail closed

  A run writes in three phases: it opens every finding first, then records
  every artifact, then resolves earlier findings. If any write fails the run
  stops and returns the error, so a criterion is never left evidenced by
  checks that failed or by scopes that did not report.

  Nothing is recorded from a source that could not be read. A `collect/1` that
  returns an error, raises, throws, exits, returns something other than
  `{:ok, results}`, or returns a malformed result (a missing or blank scope, a
  scope returned twice, checks that are not a list, a collection time that is
  not a `DateTime`) writes nothing: the criterion goes stale and reads unknown,
  rather than evidenced by something that never ran.

  Checks whose status is neither `:pass` nor `:fail`, and criteria the
  producer does not declare, are dropped. A criterion whose checks are all
  dropped gets no artifact from that scope, so it can never read as evidenced
  from them.
  """

  require Logger

  alias AshCompliance.Evidence.Failure
  alias AshCompliance.Ownership.Evidence

  @subject_type "evidence_scope"
  @check_failed_gap "evidence_producer_check_failed"
  @scope_missing_gap "evidence_producer_scope_missing"

  @typedoc "What one run recorded: one entry per criterion and scope."
  @type recorded :: %{
          criterion: String.t(),
          scope: String.t(),
          environment_class: :production | :non_production,
          artifact_id: String.t(),
          passed: non_neg_integer(),
          failed: non_neg_integer(),
          compensated: non_neg_integer()
        }

  @doc "The subject type of the artifacts and findings the runner writes."
  @spec subject_type() :: String.t()
  def subject_type, do: @subject_type

  @doc "The gap of a finding opened for a failed production check."
  @spec check_failed_gap() :: String.t()
  def check_failed_gap, do: @check_failed_gap

  @doc "The gap of a finding opened for a declared production scope that reported nothing."
  @spec scope_missing_gap() :: String.t()
  def scope_missing_gap, do: @scope_missing_gap

  @doc """
  Runs `producer` against its configuration and records the result for
  `organization_id`.

  Options:

    * `:config` - passed to `collect/1` and `scope?/2`, with `:now` added when
      absent.
    * `:production_scopes` - the scopes that are production. Default none: a
      run with no declared production scope records only non-production
      evidence.
    * `:now` - the run's clock (default now).
    * `:actor`, `:authorize?` - passed to every write. The default is
      `authorize?: false`: the runner is trusted machinery, called from the
      host's own scheduled job, and records a producer's verdict as it is.

  Returns `{:ok, recorded}` with one `t:recorded/0` per artifact, or
  `{:error, reason}`: `{:not_a_producer, module}`, `{:producer_failed, reason}`
  when nothing was written, or the first write that failed.
  """
  @spec run(module(), String.t(), keyword()) :: {:ok, [recorded()]} | {:error, term()}
  def run(producer, organization_id, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    config = opts |> Keyword.get(:config, []) |> Keyword.put_new(:now, now)
    declared = opts |> Keyword.get(:production_scopes, []) |> MapSet.new()

    run = %{
      producer: producer,
      org: organization_id,
      now: now,
      write_opts: Keyword.take(opts, [:actor, :authorize?])
    }

    with :ok <- check_producer(producer),
         {:ok, run} <- describe(run, config),
         {:ok, owned, production} <- production(producer, config, declared),
         {:ok, results} <- collect(producer, config),
         :ok <- check_results(results) do
      run = Map.put(run, :production, production)
      entries = Enum.flat_map(results, &per_criterion(run, &1))
      reported = MapSet.new(results, & &1.scope)

      missing =
        for scope <- Enum.sort(MapSet.difference(owned, reported)),
            criterion <- run.controls,
            do: {scope, criterion}

      with :ok <- open_missing(run, missing),
           :ok <- open_failed(run, entries),
           {:ok, recorded} <- each_ok(entries, &record(run, &1)),
           :ok <- resolve_passed(run, entries),
           :ok <- resolve_reported(run, results, entries) do
        {:ok, recorded}
      end
    end
  end

  defp check_producer(producer) do
    if is_atom(producer) and Code.ensure_loaded?(producer) and
         function_exported?(producer, :producer, 0) and
         function_exported?(producer, :evidence_controls, 0) and
         function_exported?(producer, :collect, 1),
       do: :ok,
       else: {:error, {:not_a_producer, producer}}
  end

  defp describe(run, config) do
    safely(fn ->
      name = run.producer.producer()
      controls = run.producer.evidence_controls()

      cond do
        not is_binary(name) or String.trim(name) == "" ->
          {:error, {:producer_failed, {:malformed_producer, name}}}

        not (is_list(controls) and Enum.all?(controls, &is_binary/1)) ->
          {:error, {:producer_failed, {:malformed_evidence_controls, controls}}}

        true ->
          {:ok, Map.merge(run, %{name: name, controls: Enum.uniq(controls), config: config})}
      end
    end)
  end

  # The declared production scopes this producer owns (`owned`, which must
  # report), and those its results may count for (`production`). A producer
  # without `scope?/2` owns none, and any declared scope it reports counts.
  defp production(producer, config, declared) do
    safely(fn ->
      if function_exported?(producer, :scope?, 2) do
        owned = MapSet.filter(declared, &(producer.scope?(&1, config) == true))
        {:ok, owned, owned}
      else
        {:ok, MapSet.new(), declared}
      end
    end)
  end

  defp collect(producer, config) do
    case safely(fn -> producer.collect(config) end) do
      {:ok, results} when is_list(results) -> {:ok, results}
      {:error, {:producer_failed, _reason}} = error -> error
      {:error, reason} -> {:error, {:producer_failed, reason}}
      other -> {:error, {:producer_failed, {:unexpected, other}}}
    end
  end

  defp safely(fun) do
    fun.()
  rescue
    error -> {:error, {:producer_failed, Exception.message(error)}}
  catch
    kind, reason -> {:error, {:producer_failed, {kind, reason}}}
  end

  # Every result is checked before anything is written: one malformed result
  # and the run records nothing.
  defp check_results(results) do
    with :ok <- each_check(results, &check_result/1) do
      scopes = Enum.map(results, & &1.scope)

      case scopes -- Enum.uniq(scopes) do
        [] -> :ok
        [twice | _] -> malformed("scope #{inspect(twice)} was returned more than once")
      end
    end
  end

  defp check_result(%{scope: scope, checks: checks, collected_at: %DateTime{}} = result)
       when is_binary(scope) and is_list(checks) do
    cond do
      String.trim(scope) == "" -> malformed("a result has a blank scope")
      not is_map(Map.get(result, :source, %{})) -> malformed("#{scope}: source is not a map")
      true -> each_check(checks, &check_check(scope, &1))
    end
  end

  defp check_result(result),
    do: malformed("expected a map with :scope, :checks and :collected_at, got #{inspect(result)}")

  defp check_check(_scope, %{id: id, status: status, criteria: criteria} = check)
       when is_binary(id) and is_atom(status) and is_list(criteria) do
    cond do
      not Enum.all?(criteria, &is_binary/1) ->
        malformed("check #{id}: criteria are not all strings")

      status == :compensated ->
        malformed("check #{id}: :compensated is derived by the runner, not reported")

      Map.has_key?(check, :compensation) ->
        check_compensation(check)

      true ->
        :ok
    end
  end

  defp check_check(scope, check),
    do:
      malformed(
        "#{scope}: expected a check with :id, :status and :criteria, got #{inspect(check)}"
      )

  defp check_compensation(%{id: id, status: status}) when status != :fail,
    do: malformed("check #{id}: :compensation is only for a :fail check, got #{inspect(status)}")

  defp check_compensation(%{id: id, compensation: compensation}) do
    with true <- is_map(compensation),
         {:ok, _checks} <- compensation_checks(Map.get(compensation, :checks), id),
         {:ok, _review_by} <- compensation_date(Map.get(compensation, :review_by)),
         :ok <- compensation_reason(Map.get(compensation, :reason)) do
      :ok
    else
      false -> malformed("check #{id}: :compensation must be a map")
      {:error, why} -> malformed("check #{id}: #{why}")
    end
  end

  defp compensation_checks(checks, id) when is_list(checks) and checks != [] do
    if Enum.all?(checks, &(is_binary(&1) and String.trim(&1) != "" and &1 != id)),
      do: {:ok, checks},
      else: {:error, ":compensation checks must be other check ids"}
  end

  defp compensation_checks(_checks, _id),
    do: {:error, ":compensation checks must be a non-empty list of check ids"}

  defp compensation_date(%Date{} = date), do: {:ok, date}
  defp compensation_date(_date), do: {:error, ":compensation review_by must be a Date"}

  defp compensation_reason(nil), do: :ok
  defp compensation_reason(reason) when is_binary(reason), do: :ok
  defp compensation_reason(_reason), do: {:error, ":compensation reason must be a string"}

  defp each_check(items, fun) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp malformed(detail), do: {:error, {:producer_failed, {:malformed_result, detail}}}

  # One entry per criterion the producer declares and at least one of the
  # scope's pass, fail or compensated checks names. Compensation is evaluated
  # over every check the criterion names, including the ones that are dropped
  # from evidence (a skipped dependency must not count as holding).
  defp per_criterion(run, result) do
    class =
      if MapSet.member?(run.production, result.scope), do: :production, else: :non_production

    for criterion <- run.controls,
        named = Enum.filter(result.checks, &(criterion in &1.criteria)),
        mine =
          named
          |> compensate(run.now)
          |> Enum.filter(&(&1.status in [:pass, :fail, :compensated])),
        mine != [] do
      failed = Enum.filter(mine, &(&1.status == :fail))
      compensated = Enum.filter(mine, &(&1.status == :compensated))

      %{
        criterion: criterion,
        scope: result.scope,
        class: class,
        collected_at: result.collected_at,
        source: Map.get(result, :source, %{}),
        checks: mine,
        failed: failed,
        compensated: compensated
      }
    end
  end

  # A failed check whose declaration still holds is recorded as compensated;
  # otherwise it stays failed. Every named check must be exactly one :pass in
  # the same result, and the review date must not have passed.
  defp compensate(checks, now) do
    today = DateTime.to_date(now)

    Enum.map(checks, fn
      %{status: :fail, compensation: compensation} = check ->
        if compensation_holds?(check, compensation, checks, today),
          do: Map.put(check, :status, :compensated),
          else: check

      check ->
        check
    end)
  end

  defp compensation_holds?(check, %{checks: declared, review_by: review_by}, checks, today) do
    Date.compare(review_by, today) != :lt and
      Enum.all?(declared, &dependency_passes?(checks, &1, check.id))
  end

  defp dependency_passes?(checks, id, self) do
    id != self and
      case Enum.filter(checks, &(Map.get(&1, :id) == id)) do
        [%{status: :pass}] -> true
        _other -> false
      end
  end

  defp open_missing(run, missing) do
    each_done(missing, fn {scope, criterion} ->
      open(
        run,
        criterion,
        scope,
        @scope_missing_gap,
        "#{scope} is a declared production scope and reported nothing in this run"
      )
    end)
  end

  defp open_failed(run, entries) do
    each_done(
      for(%{class: :production, failed: [_ | _]} = entry <- entries, do: entry),
      fn entry ->
        ids = entry.failed |> Enum.map(& &1.id) |> Enum.uniq()

        explanation =
          "#{length(entry.failed)} check(s) failed in #{entry.scope}: " <>
            Enum.join(Enum.take(ids, 10), ", ") <>
            if(length(ids) > 10, do: ", ...", else: "")

        open(run, entry.criterion, entry.scope, @check_failed_gap, explanation)
      end
    )
  end

  defp open(run, criterion, scope, gap, explanation) do
    Logger.warning("#{run.name}: #{criterion} #{explanation}")

    Failure.open(
      grain(run, criterion, scope),
      [producer: run.name, gap: gap, explanation: explanation, now: run.now] ++ run.write_opts
    )
  end

  defp record(run, entry) do
    passed = Enum.count(entry.checks, &(&1.status == :pass))
    compensated = length(entry.compensated)

    content =
      Jason.encode!(%{
        producer: run.name,
        criterion: entry.criterion,
        scope: entry.scope,
        environment_class: entry.class,
        collected_at: DateTime.to_iso8601(entry.collected_at),
        source: entry.source,
        passed: passed,
        failed: length(entry.failed),
        compensated: compensated,
        checks: Enum.map(entry.checks, &check_json/1)
      })

    with {:ok, artifact} <-
           Evidence.record(
             run.org,
             entry.criterion,
             content,
             [
               producer: run.name,
               media_type: "application/json",
               method: :test,
               collected_at: entry.collected_at,
               now: run.now,
               subject_type: @subject_type,
               subject_id: entry.scope,
               environment_class: entry.class
             ] ++ run.write_opts
           ) do
      {:ok,
       %{
         criterion: entry.criterion,
         scope: entry.scope,
         environment_class: entry.class,
         artifact_id: artifact.id,
         passed: passed,
         failed: length(entry.failed),
         compensated: compensated
       }}
    end
  end

  defp check_json(check) do
    %{
      id: check.id,
      status: check.status,
      title: Map.get(check, :title),
      resource: Map.get(check, :resource),
      detail: Map.get(check, :detail)
    }
    |> put_compensation(Map.get(check, :compensation))
  end

  defp put_compensation(json, nil), do: json

  defp put_compensation(json, compensation) do
    Map.put(json, :compensation, %{
      checks: compensation.checks,
      review_by: Date.to_iso8601(compensation.review_by),
      reason: Map.get(compensation, :reason)
    })
  end

  # A production criterion whose checks all passed closes the finding an
  # earlier failure, or an earlier missing report, opened for it.
  defp resolve_passed(run, entries) do
    each_done(
      for(%{class: :production, failed: []} = entry <- entries, do: entry),
      &resolve(run, &1.criterion, &1.scope, [], "Every check passed again in #{&1.scope}.")
    )
  end

  # A production scope that reported closes the missing-scope findings of the
  # criteria its checks did not name (those it named were handled above).
  defp resolve_reported(run, results, entries) do
    named = MapSet.new(entries, &{&1.scope, &1.criterion})

    for %{scope: scope} <- results,
        MapSet.member?(run.production, scope),
        criterion <- run.controls,
        not MapSet.member?(named, {scope, criterion}) do
      {scope, criterion}
    end
    |> each_done(fn {scope, criterion} ->
      resolve(run, criterion, scope, [gaps: [@scope_missing_gap]], "#{scope} reported again.")
    end)
  end

  defp resolve(run, criterion, scope, filter, explanation) do
    Failure.resolve(
      grain(run, criterion, scope),
      [producer: run.name, now: run.now, explanation: explanation] ++ filter ++ run.write_opts
    )
  end

  defp grain(run, criterion, scope) do
    %{
      organization_id: run.org,
      control_id: criterion,
      subject_type: @subject_type,
      subject_id: scope
    }
  end

  # Applies `fun` to each item in order, stopping at the first error.
  defp each_ok(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, _error} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, done} -> {:ok, Enum.reverse(done)}
      error -> error
    end
  end

  defp each_done(items, fun) do
    case each_ok(items, fun) do
      {:ok, _done} -> :ok
      error -> error
    end
  end
end
