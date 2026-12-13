# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.RuleSet.TrialTest do
  @moduledoc """
  Recorded evaluations answered again under a candidate (`AshCompliance.RuleSet.Trial`).

  The evaluations come out of the projector's own translation, so a change to what it records
  that the trial does not follow fails here.
  """

  use AshCompliance.DataCase, async: false

  alias AshCompliance.Domain
  alias AshCompliance.Projector
  alias AshCompliance.Projector.Facts
  alias AshCompliance.RuleSet.Trial
  alias AshCompliance.Test.RuleSets.GlobalBaseline
  alias AshCompliance.Test.Support
  alias AshRules.Ir.Bundle

  @org "0b7a1c52-5b9f-4a39-8f53-0d7f4f3a1c11"
  @now ~U[2026-09-17 10:00:00Z]

  @valid "kyc.valid_required"
  @review "kyc.review"

  defp baseline, do: GlobalBaseline.__bundle__()

  # The baseline with each rule passed through `fun`; `nil` drops it.
  defp with_rules(fun, opts \\ []) do
    bundle = baseline()
    rules = bundle.rules |> Enum.map(fun) |> Enum.reject(&is_nil/1)

    Bundle.new(
      rules ++ Keyword.get(opts, :add, []),
      Keyword.get(opts, :schema, bundle.fact_schema),
      combining: Keyword.get(opts, :combining, bundle.combining)
    )
  end

  defp only(id, fun), do: with_rules(fn rule -> if rule.id == id, do: fun.(rule), else: rule end)

  # Valid KYC asked of every active customer, not only the regulated ones.
  defp tightened do
    only("kyc.valid_required", fn rule ->
      %{rule | applicability: Enum.filter(rule.applicability, &(&1.name == "status"))}
    end)
  end

  defp event(id, control, facts, attrs \\ %{}) do
    AshCompliance.Testing.event(
      id: id,
      action: :kyc_reviewed,
      occurred_at: @now,
      metadata:
        Map.merge(
          %{
            "organization_id" => @org,
            "control_id" => control,
            "subject_type" => "customer",
            "subject_id" => "cus_1",
            "facts" => facts
          },
          attrs
        )
    )
  end

  defp facts(jurisdiction, kyc, reviewed) do
    [["customer", "status", "active"], ["customer", "jurisdiction", jurisdiction]] ++
      if(kyc == nil, do: [], else: [["customer", "has_valid_kyc", kyc]]) ++
      if(reviewed == nil, do: [], else: [["customer", "reviewed", reviewed]])
  end

  # What the projector records for `event` under `bundle`.
  defp recorded(event, bundle) do
    before = Domain.list_evaluations!(authorize?: false) |> MapSet.new(& &1.id)
    metadata = event.metadata

    row = %{
      organization_id: metadata["organization_id"],
      control_id: metadata["control_id"],
      status: nil,
      first_seen_at: nil,
      resolved_at: nil
    }

    {:ok, _ops} = Projector.translate(event, row, bundle, [])

    [evaluation] =
      Domain.list_evaluations!(authorize?: false) |> Enum.reject(&(&1.id in before))

    evaluation
  end

  defp trial(candidate, events, opts \\ []) do
    bundle = Keyword.get(opts, :under, baseline())
    evaluations = Enum.map(events, &recorded(&1, bundle))
    change = Keyword.get(opts, :change, & &1)

    {:ok, report} =
      Trial.run(candidate, Enum.map(evaluations, change),
        events: Map.get(Map.new(opts), :events, Map.new(events, &{to_string(&1.id), &1})),
        bundles: Keyword.get(opts, :bundles, [bundle])
      )

    assert Enum.sort(Map.keys(report.counts)) == Enum.sort(Trial.kinds())
    assert Enum.sum(Map.values(report.counts)) == length(report.cases)
    report
  end

  defp one(candidate, event, opts \\ []) do
    control = event.metadata["control_id"]
    report = trial(candidate, [event], opts)
    Enum.find(report.cases, &(&1.control_id == control))
  end

  describe "the answer on the evaluation's own control" do
    test "is unchanged under the same rules, whatever it was" do
      for {facts, control} <- [
            {facts("regulated", true, true), @valid},
            {facts("regulated", false, true), @valid},
            {facts("regulated", nil, true), @valid},
            {facts("domestic", nil, nil), @review}
          ] do
        assert %{kind: :unchanged, reason: nil, changed_rules: []} =
                 one(baseline(), event(1, control, facts))
      end
    end

    test "flips are typed, naming the rule and its declared severity" do
      for {kyc, before, after_, kind} <- [
            {false, :compliant, :noncompliant, :pass_to_fail},
            {nil, :compliant, :unknown, :known_to_unknown}
          ] do
        assert %{
                 kind: ^kind,
                 before: ^before,
                 after: ^after_,
                 severity: :medium,
                 changed_rules: [%{rule_id: "kyc.valid_required"}]
               } = one(tightened(), event(1, @valid, facts("domestic", kyc, true)))
      end

      for {kyc, before, after_, kind} <- [
            {false, :noncompliant, :compliant, :fail_to_pass},
            {nil, :unknown, :compliant, :unknown_to_known}
          ] do
        assert %{kind: ^kind, before: ^before, after: ^after_} =
                 one(baseline(), event(1, @valid, facts("domestic", kyc, true)),
                   under: tightened()
                 )
      end
    end

    test "a second failure is a flip although the overall outcome does not change" do
      # Never reviewed, so the overall outcome is noncompliant before and after.
      flip = one(tightened(), event(1, @valid, facts("domestic", false, nil)))
      assert {flip.kind, flip.before, flip.after} == {:pass_to_fail, :compliant, :noncompliant}

      assert %{kind: :unchanged, before: :noncompliant} =
               one(tightened(), event(2, @review, facts("domestic", false, nil)))
    end

    test "the same answer for another reason is neither a flip nor unchanged" do
      case_ = one(tightened(), event(1, @valid, facts("domestic", true, true)))
      assert case_.kind == :same_answer
      assert case_.kind not in Trial.flips()
    end

    test "a control whose rule the candidate drops would be unknown" do
      dropped = only("kyc.valid_required", fn _rule -> nil end)

      assert %{kind: :known_to_unknown, after: :unknown, severity: :medium} =
               one(dropped, event(1, @valid, facts("regulated", true, true)))
    end

    test "a control no rule is filed under is unknown before and after" do
      assert %{kind: :unchanged, before: :unknown, after: :unknown, severity: nil} =
               one(tightened(), event(1, "elsewhere", facts("regulated", true, true)))
    end

    test "an evaluation with no control is compared on the overall outcome" do
      assert %{kind: :pass_to_fail, control_id: nil, severity: :medium} =
               one(tightened(), event(1, nil, facts("domestic", false, true)))

      # Failing already, and the changed rule now fails too.
      assert %{kind: :same_answer, control_id: nil, before: :noncompliant} =
               one(tightened(), event(2, nil, facts("domestic", false, nil)))
    end
  end

  describe "a control with no evaluation of its own" do
    test "gets a case when its answer would differ" do
      report = trial(tightened(), [event(1, @review, facts("domestic", false, true))])

      assert [
               %{kind: :pass_to_fail, control_id: @valid, subject_id: "cus_1"},
               %{kind: :unchanged, control_id: @review}
             ] = report.cases
    end

    test "a control the candidate adds is unknown before, and silent where it does not apply" do
      [rule | _] = baseline().rules
      outcome = %{rule.outcome | gap: "kyc.new"}

      added = fn changes ->
        with_rules(& &1, add: [struct!(rule, [id: "new", outcome: outcome] ++ changes)])
      end

      event = event(1, @review, facts("regulated", false, true))
      [review] = Enum.filter(baseline().rules, &(&1.outcome.gap == @review))

      applies = added.(applicability: review.applicability, severity: :critical)

      assert [
               %{
                 control_id: "kyc.new",
                 kind: :unknown_to_known,
                 before: :unknown,
                 severity: :critical
               }
               | _
             ] =
               trial(applies, [event]).cases

      status = hd(review.applicability)
      suspended = added.(applicability: [%{status | value: "suspended"}])
      assert [%{control_id: @review, kind: :unchanged}] = trial(suspended, [event]).cases
    end

    test "is not repeated when the control was evaluated on the same facts" do
      facts = facts("domestic", false, true)
      report = trial(tightened(), [event(1, @review, facts), event(2, @valid, facts)])

      assert [%{control_id: @valid, evaluation_ids: [_one]}, %{control_id: @review}] =
               report.cases
    end
  end

  test "evaluations that asked the same thing are one case with every id" do
    facts = facts("domestic", false, true)
    report = trial(tightened(), [event(1, @valid, facts), event(2, @valid, facts)])

    assert [%{kind: :pass_to_fail, evaluation_ids: ids}] = report.cases
    assert length(ids) == 2
  end

  describe "an evaluation that cannot be compared is unreproducible, never unchanged" do
    setup do
      %{event: event(1, @valid, facts("regulated", true, true))}
    end

    defp refused(event, opts), do: one(baseline(), event, opts)

    test "without its event", %{event: event} do
      assert %{
               kind: :unreproducible,
               reason: %{code: :source_event_missing},
               before: nil,
               after: nil
             } =
               refused(event, events: %{})

      assert %{kind: :unreproducible, reason: %{code: :source_event_missing}} =
               refused(event, change: &%{&1 | source_event_id: nil})
    end

    test "when the event is another organization's", %{event: event} do
      other = put_in(event.metadata["organization_id"], Ecto.UUID.generate())

      assert %{kind: :unreproducible, reason: %{code: :event_of_another_organization}} =
               refused(event, events: %{"1" => other})
    end

    test "when the event no longer holds the facts", %{event: event} do
      # The other facts give the recorded outcome too, so only the hash tells.
      other = event(1, @valid, facts("domestic", true, true))

      assert %{kind: :unreproducible, reason: %{code: :facts_changed}} =
               refused(event, events: %{"1" => other})

      assert %{kind: :unreproducible, reason: %{code: :facts_unreadable}} =
               refused(event, events: %{"1" => put_in(event.metadata["facts"], "not a list")})

      assert %{kind: :unreproducible, reason: %{code: :facts_changed}} =
               refused(event, change: &%{&1 | fact_snapshot_hash: nil})
    end

    test "when the recorded bundle is not given, or cannot read the facts", %{event: event} do
      assert %{kind: :unreproducible, reason: %{code: :recorded_bundle_missing}} =
               refused(event, bundles: [tightened()])

      unknown = event(1, @valid, [["customer", "undeclared", true]])

      assert %{kind: :unreproducible, reason: %{code: :facts_unreadable}} =
               refused(event,
                 events: %{"1" => unknown},
                 change: &%{&1 | fact_snapshot_hash: Facts.snapshot_hash(unknown)}
               )
    end

    test "when the recorded outcome does not come out again", %{event: event} do
      assert %{
               kind: :unreproducible,
               reason: %{code: :does_not_reproduce, detail: "it gives compliant"}
             } =
               refused(event, change: &%{&1 | outcome: :unknown})
    end

    test "when the recorded answer on the control is an error" do
      # Two rules under one control, both applicable, where only one may be.
      sole =
        with_rules(&%{&1 | outcome: %{&1.outcome | gap: @valid}}, combining: :only_one_applicable)

      event = event(1, @valid, facts("regulated", true, true))

      assert %{kind: :unreproducible, reason: %{code: :recorded_error}} =
               one(baseline(), event, under: sole)
    end

    test "when the candidate asks for a fact nobody recorded, on that control only" do
      schema = baseline().fact_schema
      screened = AshRules.Ir.Fact.new("screened", :boolean, missing: :no_fact)
      schema = %{schema | facts: schema.facts ++ [screened]}

      candidate =
        with_rules(
          fn rule ->
            if rule.id == "kyc.review_required" do
              [condition] = rule.failure_conditions
              %{rule | failure_conditions: [%{condition | name: "screened"}], severity: :high}
            else
              rule
            end
          end,
          schema: schema
        )

      facts = facts("regulated", true, true)
      report = trial(candidate, [event(1, @review, facts), event(2, @valid, facts)])

      assert [
               %{
                 kind: :unreproducible,
                 control_id: @review,
                 before: :compliant,
                 after: nil,
                 severity: :high,
                 reason: %{code: :unrecorded_facts, detail: "kyc.review_required reads screened"}
               },
               %{kind: :unchanged, control_id: @valid}
             ] = report.cases

      assert %{kind: :unreproducible, reason: %{code: :unrecorded_facts}} =
               one(candidate, event(3, nil, facts))
    end

    test "its severity is the highest declared on the control's rules", %{event: event} do
      assert %{severity: :medium} = refused(event, events: %{})

      assert %{severity: :high} =
               refused(event(1, @review, facts("regulated", true, true)), events: %{})

      critical = only("kyc.valid_required", &%{&1 | severity: :critical})
      assert %{severity: :critical} = one(critical, event, events: %{})

      assert %{severity: nil} =
               refused(event(1, "elsewhere", facts("regulated", true, true)), events: %{})
    end
  end

  describe "a candidate that cannot answer has failed" do
    test "when it refuses the recorded facts" do
      schema = baseline().fact_schema

      facts =
        Enum.map(schema.facts, fn fact ->
          if fact.name == "jurisdiction", do: %{fact | type: :integer}, else: fact
        end)

      # No rule reads the fact any more; the candidate still declares it as a number.
      candidate =
        with_rules(
          fn rule ->
            %{rule | applicability: Enum.filter(rule.applicability, &(&1.name == "status"))}
          end,
          schema: %{schema | facts: facts}
        )

      assert %{kind: :failed, reason: %{code: :candidate_refused}, after: nil} =
               one(candidate, event(1, @valid, facts("regulated", true, true)))
    end

    test "when its answer on the control is an error" do
      sole =
        with_rules(&%{&1 | outcome: %{&1.outcome | gap: @valid}}, combining: :only_one_applicable)

      assert %{kind: :failed, before: :compliant, after: nil, reason: %{code: :candidate_error}} =
               one(sole, event(1, @valid, facts("regulated", true, true)))
    end
  end

  test "a bundle that cannot be stored is an error, not an empty report" do
    broken = %{baseline() | rules: [%{hd(baseline().rules) | id: <<255>>}]}
    assert {:error, {:invalid_bundle, _}} = Trial.run(broken, [])
    assert {:error, {:invalid_bundle, _}} = Trial.run(baseline(), [], bundles: [broken])
  end

  describe "compiling a draft as if it were active" do
    setup do
      org = Ecto.UUID.generate()
      name = "rs-" <> Support.unique()

      draft = fn revision, bundle, attrs ->
        Support.rule_set_revision(
          [
            organization_id: org,
            name: name,
            revision: revision,
            layer: :tenant_strengthening,
            rules_json: AshRules.Ir.encode!(bundle)
          ] ++ attrs
        )
      end

      %{org: org, name: name, draft: draft}
    end

    defp activate(revision) do
      revision
      |> Domain.validate_rule_set_revision!(authorize?: false)
      |> Domain.approve_rule_set_revision!(authorize?: false)
      |> Domain.activate_rule_set_revision!(authorize?: false)
    end

    defp compile(org, opts \\ []) do
      AshCompliance.Compiler.compile([organization_id: org] ++ opts)
    end

    test "it takes the place of the active revision of its name, and writes nothing", context do
      activate(context.draft.("1", baseline(), []))
      second = context.draft.("2", tightened(), [])

      {:ok, now, _} = compile(context.org)
      {:ok, candidate, _} = compile(context.org, candidate: second)

      assert Trial.rules_hash(now) == Trial.rules_hash(baseline())
      assert Trial.rules_hash(candidate) == Trial.rules_hash(tightened())
      assert Domain.get_rule_set_revision_by_id!(second.id, authorize?: false).status == :draft

      # What the trial measured is what goes into force.
      activate(second)
      {:ok, after_, _} = compile(context.org)
      assert Trial.rules_hash(after_) == Trial.rules_hash(candidate)
    end

    test "one that is active already is not read twice", context do
      active = activate(context.draft.("1", baseline(), []))
      {:ok, candidate, lineage} = compile(context.org, candidate: active)
      assert Trial.rules_hash(candidate) == Trial.rules_hash(baseline())
      assert length(lineage) == 1
    end

    test "another organization's draft and a declared scheme's are refused", context do
      draft = context.draft.("1", baseline(), [])
      assert {:error, message} = compile(Ecto.UUID.generate(), candidate: draft)
      assert message =~ "another organization"

      assert {:error, message} = compile(context.org, candidate: %{draft | scheme: "Some.Scheme"})
      assert message =~ "layering scheme"
    end

    test "one that does not decode is an error", context do
      draft = %{context.draft.("1", baseline(), []) | rules_json: "{broken"}
      assert {:error, _} = compile(context.org, candidate: draft)
    end
  end
end
