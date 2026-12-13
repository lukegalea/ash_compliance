# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.RuleSet.Trial do
  @moduledoc """
  Recorded evaluations answered again under a candidate bundle, control by control.

  Before a draft `AshCompliance.Resources.RuleSetRevision` goes into force, the question is
  which subjects would get another answer. `run/3` takes recorded `ComplianceEvaluation`s,
  the events they were made from and the bundles they were made under, replays each through
  `AshRules.Replay`, and says what would happen to the answer on each control:

      {:ok, candidate, _lineage} =
        AshCompliance.Compiler.compile(organization_id: org, candidate: draft)

      AshCompliance.RuleSet.Trial.run(candidate, evaluations,
        events: events_by_id,
        bundles: recorded_bundles
      )

  It is pure: it reads only its arguments. What to load, how much of it, where to keep the
  report and who answers for a flip are the host's.

  ## What a case says

  An evaluation records one control, but its `outcome` is the whole bundle's. So the answer
  compared here is the control's own, read as the projector reads it for a finding: the
  rules filed under the control, by the bundle's combining algorithm, where `:not_applicable`
  is `:compliant` and no rule at all is `:unknown`. An evaluation with no control is compared
  on the overall outcome.

  | kind | the answer on this control |
  | --- | --- |
  | `:pass_to_fail` | was compliant, would be noncompliant |
  | `:fail_to_pass` | was noncompliant, would be compliant |
  | `:known_to_unknown` | had an answer, would have none |
  | `:unknown_to_known` | had no answer, would have one |
  | `:unreproducible` | cannot be compared: the recording does not give the recorded answer again, or the candidate asks for a fact nobody recorded |
  | `:failed` | the candidate could not answer: it refused the recorded facts or ended in an error |
  | `:same_answer` | the same, for another reason: a rule's outcome changed |
  | `:unchanged` | the same, rule by rule |

  The first six are `flips/0`. Nothing that could not be compared is ever `:unchanged`.

  A control with no evaluation of its own also gets a case when its answer for a recorded set
  of facts would differ, so that a control the candidate adds or drops is seen. Evaluations
  that asked the same thing and got the same case are one case, with every id in
  `evaluation_ids`.

  ## Severity

  `severity` is the highest one declared on the rules the case is about: the ones whose
  outcome changed, the ones that read an unrecorded fact, or, when neither names one, all
  rules filed under the control in either bundle. Every rule of a stored bundle declares one.
  `nil` means that neither bundle files a rule under the control, so nothing says how much it
  matters. A reader treats it as unknown, not as low.
  """

  alias AshCompliance.BundleForm
  alias AshCompliance.Projector.Facts
  alias AshRules.Ir.Bundle
  alias AshRules.Replay

  @flips [
    :pass_to_fail,
    :fail_to_pass,
    :known_to_unknown,
    :unknown_to_known,
    :unreproducible,
    :failed
  ]

  @kinds @flips ++ [:same_answer, :unchanged]

  # Worst first. A case with none sorts above the ones somebody graded `:medium`.
  @severities [:critical, :high, nil, :medium, :low]

  @type kind ::
          :pass_to_fail
          | :fail_to_pass
          | :known_to_unknown
          | :unknown_to_known
          | :unreproducible
          | :failed
          | :same_answer
          | :unchanged

  @typedoc "`before` and `after` are `nil` where there is no answer the recording vouches for."
  @type trial_case :: %{
          kind: kind(),
          evaluation_ids: [term()],
          control_id: String.t() | nil,
          subject_type: String.t() | nil,
          subject_id: String.t() | nil,
          before: :compliant | :noncompliant | :unknown | nil,
          after: :compliant | :noncompliant | :unknown | nil,
          changed_rules: [Replay.rule_change()],
          severity: AshRules.Ir.Rule.severity() | nil,
          reason: reason() | nil,
          fact_snapshot_hash: String.t() | nil,
          bundle_hash: String.t() | nil
        }

  @typedoc """
  Why a case could not be compared. `code` is one of `:source_event_missing`,
  `:event_of_another_organization`, `:facts_changed`, `:facts_unreadable`, `:recorded_error`
  (the recorded answer on this control is an error), `:candidate_error`, or one of
  `AshRules.Replay`'s reasons. `detail` is text for a person.
  """
  @type reason :: %{code: atom(), detail: String.t() | nil}

  @type report :: %{
          bundle_hash: String.t(),
          rules_hash: String.t(),
          counts: %{kind() => non_neg_integer()},
          cases: [trial_case()]
        }

  @doc "The kinds of case that are a flip: each one changes an answer or cannot say that it does not."
  @spec flips() :: [kind(), ...]
  def flips, do: @flips

  @doc "Every kind of case, flips first."
  @spec kinds() :: [kind(), ...]
  def kinds, do: @kinds

  @doc """
  The hash of what `bundle` decides by: its rules, fact schema and combining algorithm,
  without the revision string.

  A compiled bundle's `content_hash` covers its manifest revision, which names the layers it
  came from, so the same rules compiled before and after a revision goes into force can have
  two content hashes. This one is the same.
  """
  @spec rules_hash(Bundle.t()) :: String.t()
  def rules_hash(%Bundle{} = bundle),
    do: Bundle.new(bundle.rules, bundle.fact_schema, combining: bundle.combining).content_hash

  @doc """
  Answers `evaluations` again under `candidate`.

  Options:

    * `:events` - the source events, as a map from the id (a string, as the evaluation's
      `source_event_id`) to the event, a map or the event log's row. An evaluation whose event
      is not in it is `:unreproducible`.
    * `:bundles` - the bundles the evaluations were made under (`AshRules.Ir.Bundle`), looked
      up by content hash. One that is not given makes its evaluations `:unreproducible`.
    * `:facts` - the projector's fact extraction strategy, default `:metadata`
      (`AshCompliance.Projector.Facts`).

  `{:error, reason}` when the candidate or one of the bundles is not one that can be stored.
  """
  @spec run(Bundle.t(), [map()], keyword()) :: {:ok, report()} | {:error, term()}
  def run(%Bundle{} = candidate, evaluations, opts \\ []) when is_list(evaluations) do
    with {:ok, candidate} <- BundleForm.normalize(candidate),
         {:ok, bundles} <- normalized(Keyword.get(opts, :bundles, [])) do
      events = opts |> Keyword.get(:events, %{}) |> Map.new(fn {id, e} -> {id, plain(e)} end)
      facts = Keyword.take(opts, [:facts])

      cases =
        evaluations
        |> Enum.map(&replayed(&1, candidate, bundles, events, facts))
        |> cases(candidate, bundles)

      counts = Enum.frequencies_by(cases, & &1.kind)

      {:ok,
       %{
         bundle_hash: candidate.content_hash,
         rules_hash: rules_hash(candidate),
         counts: Map.new(@kinds, &{&1, Map.get(counts, &1, 0)}),
         cases: cases
       }}
    end
  end

  # The projector reads a drained event, which is a map; a host may load the row itself.
  defp plain(event) when is_struct(event), do: Map.from_struct(event)
  defp plain(event), do: event

  defp normalized(bundles) do
    Enum.reduce_while(bundles, {:ok, %{}}, fn bundle, {:ok, acc} ->
      case BundleForm.normalize(bundle) do
        {:ok, bundle} -> {:cont, {:ok, Map.put(acc, bundle.content_hash, bundle)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # --- one evaluation ------------------------------------------------------------

  # `{evaluation, replay case}` or `{evaluation, reason}`.
  defp replayed(evaluation, candidate, bundles, events, opts) do
    with {:ok, event} <- event(evaluation, events),
         :ok <- same_facts(evaluation, event),
         {:ok, facts} <- facts(evaluation, event, bundles, opts) do
      recording = %{
        id: evaluation.id,
        facts: facts,
        outcome: evaluation.outcome,
        bundle_hash: evaluation.bundle_hash
      }

      %{cases: [replayed]} =
        Replay.run(candidate, [recording], bundles: Map.values(bundles))

      {evaluation, replayed}
    else
      {:unreproducible, reason} -> {evaluation, reason}
    end
  end

  defp event(%{source_event_id: id} = evaluation, events) do
    case id && Map.get(events, id) do
      nil ->
        unreproducible(:source_event_missing, id && "event #{id}")

      event ->
        if metadata(event)["organization_id"] == evaluation.organization_id,
          do: {:ok, event},
          else: unreproducible(:event_of_another_organization, "event #{id}")
    end
  end

  # The evaluation pins the facts it was made from. An event that no longer hashes to them is
  # not the recording, however well it evaluates.
  defp same_facts(evaluation, event) do
    if Facts.snapshot_hash(event) == evaluation.fact_snapshot_hash,
      do: :ok,
      else: unreproducible(:facts_changed, nil)
  rescue
    error -> unreproducible(:facts_unreadable, Exception.message(error))
  end

  defp facts(evaluation, event, bundles, opts) do
    case Map.fetch(bundles, evaluation.bundle_hash) do
      :error ->
        unreproducible(:recorded_bundle_missing, nil)

      {:ok, bundle} ->
        case Facts.extract(opts, event, bundle) do
          {:ok, facts} -> {:ok, facts}
          {:error, reason} -> unreproducible(:facts_unreadable, text(reason))
        end
    end
  rescue
    error -> unreproducible(:facts_unreadable, Exception.message(error))
  end

  defp metadata(event), do: Map.get(event, :metadata) || %{}

  defp unreproducible(code, detail), do: {:unreproducible, reason(code, detail)}

  # --- cases ---------------------------------------------------------------------

  defp cases(replayed, candidate, bundles) do
    rules = fn evaluation, control ->
      [candidate, Map.get(bundles, evaluation.bundle_hash)]
      |> Enum.reject(&is_nil/1)
      |> Enum.flat_map(& &1.rules)
      |> Enum.filter(&(control == :overall or &1.outcome.gap == control))
    end

    own = Enum.map(replayed, fn {evaluation, result} -> own_case(evaluation, result, rules) end)

    covered =
      MapSet.new(replayed, fn {evaluation, _} -> {asked(evaluation), evaluation.control_id} end)

    others =
      for {evaluation, %{gaps: gaps}} <- replayed,
          gap <- gaps,
          {asked(evaluation), gap.gap} not in covered,
          compared = compare(gap),
          differs?(gap, compared),
          do: build(evaluation, gap.gap, compared, rules)

    (own ++ others)
    |> Enum.group_by(&Map.delete(&1, :evaluation_ids))
    |> Enum.map(fn {shared, same} ->
      ids = same |> Enum.flat_map(& &1.evaluation_ids) |> Enum.uniq()
      Map.put(shared, :evaluation_ids, ids)
    end)
    |> Enum.sort_by(
      &{Enum.find_index(@kinds, fn kind -> kind == &1.kind end), severity_rank(&1.severity),
       to_string(&1.control_id), to_string(&1.subject_type), to_string(&1.subject_id),
       to_string(&1.fact_snapshot_hash), to_string(&1.bundle_hash)}
    )
  end

  # What was asked: a subject, the facts about it and the rules it was asked under.
  defp asked(evaluation),
    do:
      {evaluation.subject_type, evaluation.subject_id, evaluation.fact_snapshot_hash,
       evaluation.bundle_hash}

  defp own_case(evaluation, %{code: _code} = reason, rules),
    do: build(evaluation, evaluation.control_id, broken(:unreproducible, reason), rules)

  defp own_case(%{control_id: nil} = evaluation, replayed, rules) do
    compared =
      case replayed do
        %{outcome: :unreproducible, reason: {:unrecorded_facts, unrecorded}} ->
          compare(%{before: nil, after: nil, changed_rules: [], unrecorded: unrecorded})

        %{outcome: :unreproducible} ->
          not_replayed(replayed)

        replayed ->
          compare(Map.put(Map.take(replayed, [:before, :after, :changed_rules]), :unrecorded, []))
      end

    build(evaluation, :overall, compared, rules)
  end

  defp own_case(evaluation, %{gaps: []} = replayed, rules),
    do: build(evaluation, evaluation.control_id, no_gaps(replayed), rules)

  defp own_case(%{control_id: control} = evaluation, %{gaps: gaps}, rules) do
    gap =
      Enum.find(gaps, &(&1.gap == control)) ||
        %{before: nil, after: nil, changed_rules: [], unrecorded: []}

    build(evaluation, control, compare(gap), rules)
  end

  # The replay answered by gap for nothing: it could not be replayed, or both bundles are
  # empty, and then no rule is filed anywhere.
  defp no_gaps(%{outcome: :unreproducible} = replayed), do: not_replayed(replayed)

  defp no_gaps(_replayed),
    do: compare(%{before: nil, after: nil, changed_rules: [], unrecorded: []})

  defp not_replayed(%{reason: {:candidate_refused, _} = reason}),
    do: broken(:failed, reason(reason))

  defp not_replayed(%{reason: reason}), do: broken(:unreproducible, reason(reason))

  defp broken(kind, reason),
    do: %{kind: kind, before: nil, after: nil, changed_rules: [], rule_ids: [], reason: reason}

  defp compare(%{unrecorded: [_ | _] = unrecorded} = gap) do
    %{
      broken(:unreproducible, reason({:unrecorded_facts, unrecorded}))
      | before: if(gap.before not in [nil, :error], do: answer(gap.before)),
        rule_ids: Enum.map(unrecorded, & &1.rule_id)
    }
  end

  defp compare(%{before: :error}), do: broken(:unreproducible, reason(:recorded_error, nil))

  defp compare(%{after: :error} = gap) do
    %{
      broken(:failed, reason(:candidate_error, nil))
      | before: answer(gap.before),
        changed_rules: gap.changed_rules,
        rule_ids: Enum.map(gap.changed_rules, & &1.rule_id)
    }
  end

  defp compare(gap) do
    {before, after_} = {answer(gap.before), answer(gap.after)}

    %{
      kind: kind(before, after_, gap.changed_rules),
      before: before,
      after: after_,
      changed_rules: gap.changed_rules,
      rule_ids: Enum.map(gap.changed_rules, & &1.rule_id),
      reason: nil
    }
  end

  # As `AshCompliance.Projector` reads a control for its finding.
  defp answer(nil), do: :unknown
  defp answer(:not_applicable), do: :compliant
  defp answer(outcome), do: outcome

  defp kind(same, same, []), do: :unchanged
  defp kind(same, same, _changed), do: :same_answer
  defp kind(:compliant, :noncompliant, _changed), do: :pass_to_fail
  defp kind(:noncompliant, :compliant, _changed), do: :fail_to_pass
  defp kind(:unknown, _known, _changed), do: :unknown_to_known
  defp kind(_known, :unknown, _changed), do: :known_to_unknown

  # A control nobody evaluated here: only what would be another answer. One bundle not filing
  # it and the other not applying it is no answer on either side.
  defp differs?(%{before: nil, after: :not_applicable}, _compared), do: false
  defp differs?(%{before: :not_applicable, after: nil, unrecorded: []}, _compared), do: false
  defp differs?(_gap, %{kind: kind}), do: kind in @flips

  defp build(evaluation, control, compared, rules) do
    named = Enum.filter(rules.(evaluation, control), &(&1.id in compared.rule_ids))
    about = if named == [], do: rules.(evaluation, control), else: named

    compared
    |> Map.delete(:rule_ids)
    |> Map.merge(%{
      evaluation_ids: [evaluation.id],
      control_id: if(control != :overall, do: control),
      subject_type: evaluation.subject_type,
      subject_id: evaluation.subject_id,
      severity: about |> Enum.map(& &1.severity) |> Enum.min_by(&severity_rank/1, fn -> nil end),
      fact_snapshot_hash: evaluation.fact_snapshot_hash,
      bundle_hash: evaluation.bundle_hash
    })
  end

  defp severity_rank(severity), do: Enum.find_index(@severities, &(&1 == severity))

  # --- reasons -------------------------------------------------------------------

  defp reason(code) when is_atom(code), do: reason(code, nil)

  defp reason({:does_not_reproduce, outcome}),
    do: reason(:does_not_reproduce, "it gives #{outcome}")

  defp reason({:unrecorded_facts, rules}) do
    reason(
      :unrecorded_facts,
      Enum.map_join(rules, "; ", &"#{&1.rule_id} reads #{Enum.join(&1.predicates, ", ")}")
    )
  end

  defp reason({code, detail}), do: reason(code, text(detail))

  defp reason(code, detail), do: %{code: code, detail: detail}

  defp text(detail) when is_binary(detail), do: detail
  defp text(detail), do: inspect(detail)
end
