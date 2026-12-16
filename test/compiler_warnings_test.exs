# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.CompilerWarningsTest do
  @moduledoc """
  Two active rule sets of one layer that declare one rule differently, and two active
  revisions of one shared rule set, are named and refused (`AshCompliance.Compiler.Warnings`).
  """

  use AshCompliance.DataCase, async: true

  alias AshCompliance.Compiler
  alias AshCompliance.Compiler.Warnings
  alias AshCompliance.Domain
  alias AshCompliance.Test.RuleSets.TenantStrengthening
  alias AshCompliance.Test.Support
  alias AshRules.Ir.Bundle

  @now ~U[2026-09-17 12:00:00Z]
  @rule "acct.balance_frozen"

  # The tenant strengthening set, its one rule at `severity`.
  defp strict(severity) do
    bundle = TenantStrengthening.__bundle__()
    Bundle.new(Enum.map(bundle.rules, &%{&1 | severity: severity}), bundle.fact_schema)
  end

  defp draft(org, name, layer, bundle, revision \\ "1") do
    Support.rule_set_revision(
      organization_id: org,
      name: name,
      revision: revision,
      layer: layer,
      combining: :deny_overrides,
      rules_json: AshRules.Ir.encode!(bundle),
      content_hash: bundle.content_hash,
      as_of: @now
    )
  end

  defp activate(revision) do
    as = [authorize?: false, as_of: @now]

    revision
    |> Domain.validate_rule_set_revision!(as)
    |> Domain.approve_rule_set_revision!(as)
    |> Domain.activate_rule_set_revision!(as)
  end

  defp active(org, name, layer, bundle, revision \\ "1"),
    do: org |> draft(name, layer, bundle, revision) |> activate()

  defp warnings(org, opts \\ []) do
    {:ok, warnings} = Compiler.warnings([organization_id: org, now: @now] ++ opts)
    warnings
  end

  defp shared_revision(name, revision) do
    %{
      id: Ecto.UUID.generate(),
      name: name,
      revision: revision,
      organization_id: nil,
      layer: :tenant_strengthening
    }
  end

  defp names(warning), do: Enum.map(warning.rule_sets, & &1.name)

  describe "two rule sets of one layer that declare one rule differently" do
    test "are named, with the rule and the declaration that applies" do
      org = Ecto.UUID.generate()
      active(org, "b", :tenant_strengthening, strict(:low))
      active(org, "a", :tenant_strengthening, strict(:critical))

      assert [warning] = warnings(org)

      assert %{
               kind: :rule_declared_differently,
               layer: :tenant_strengthening,
               rule_id: @rule,
               applies: %{name: "a", revision: "1"}
             } = warning

      assert names(warning) == ["a", "b"]
      assert warning.message =~ ~s("a" and "b")
      assert warning.message =~ @rule
      assert warning.message =~ ~s(the declaration of "a" applies)
      assert {warning.term, warning.value} == {@rule, "a 1, b 1"}
    end

    test "are refused, with both sets and the rule named" do
      org = Ecto.UUID.generate()
      active(org, "a", :tenant_strengthening, strict(:critical))
      active(org, "b", :tenant_strengthening, strict(:low))

      assert {:error, [message]} = Compiler.compile(organization_id: org, now: @now)

      assert message ==
               ~s(the rule sets "a" and "b" of the layer tenant_strengthening declare the rule ) <>
                 ~s("#{@rule}" differently: declare it alike in each, or in one of them only)

      assert {:error, _error} =
               Domain.compile_policy_bundle(%{organization_id: org, now: @now},
                 authorize?: false
               )
    end

    test "of three, two alike, are named together" do
      org = Ecto.UUID.generate()
      active(org, "a", :tenant_strengthening, strict(:critical))
      active(org, "b", :tenant_strengthening, strict(:critical))
      active(org, "c", :tenant_strengthening, strict(:low))

      assert [warning] = warnings(org)
      assert names(warning) == ["a", "b", "c"]
      assert warning.message =~ ~s("a", "b" and "c")
    end

    test "a shared one and the organization's own are named, the shared one first" do
      org = Ecto.UUID.generate()
      active(org, "a", :tenant_strengthening, strict(:low))
      active(nil, "shared-#{org}", :tenant_strengthening, strict(:critical))

      assert [warning] = warnings(org)
      assert names(warning) == ["shared-#{org}", "a"]
      assert warning.applies.organization_id == nil
    end
  end

  describe "no warning" do
    test "for one rule declared alike in two sets of one layer" do
      org = Ecto.UUID.generate()
      active(org, "a", :tenant_strengthening, strict(:critical))
      active(org, "b", :tenant_strengthening, strict(:critical))

      assert warnings(org) == []
      assert {:ok, _bundle, _lineage} = Compiler.compile(organization_id: org, now: @now)
    end

    test "for a set of another layer that declares the rule differently" do
      org = Ecto.UUID.generate()
      active(org, "outer", :global_mandatory, strict(:critical))
      active(org, "inner", :tenant_strengthening, strict(:low))

      assert warnings(org) == []
      assert {:ok, bundle, _lineage} = Compiler.compile(organization_id: org, now: @now)
      assert [%{severity: :critical}] = bundle.rules
    end

    test "for an approved replacement of the rule" do
      org = Ecto.UUID.generate()
      active(org, "a", :tenant_strengthening, strict(:critical))

      Domain.create_policy_override!(
        %{
          organization_id: org,
          kind: :replace,
          rule_id: @rule,
          reason: "equivalent local control",
          approver: "security-officer",
          requested_by: "ops-engineer",
          approved_at: DateTime.add(@now, -60, :second),
          scope_subject_type: "team",
          scope_subject_id: "t",
          replacement_rules_json: AshRules.Ir.encode!(strict(:low)),
          compensating_controls: []
        },
        as_of: @now,
        authorize?: false
      )

      assert warnings(org) == []
    end

    test "for an organization's own set and its next revision, which succeeds it" do
      org = Ecto.UUID.generate()
      active(org, "a", :tenant_strengthening, strict(:critical))
      active(org, "a", :tenant_strengthening, strict(:low), "2")

      assert warnings(org) == []
    end
  end

  describe "a shared rule set" do
    test "has one active revision: activating the next retires the one in force" do
      org = Ecto.UUID.generate()
      name = "shared-#{org}"
      first = active(nil, name, :tenant_strengthening, strict(:critical))
      active(nil, name, :tenant_strengthening, strict(:low), "2")

      assert Domain.get_rule_set_revision_by_id!(first.id, authorize?: false).status == :retired
      assert warnings(org) == []
      assert {:ok, bundle, _lineage} = Compiler.compile(organization_id: org, now: @now)
      assert [%{severity: :low}] = bundle.rules
    end

    test "with two active revisions, made before activation retired the first, is refused" do
      name = "shared"
      revisions = for r <- ["2", "1"], do: shared_revision(name, r)

      assert [warning] = revisions |> Enum.map(&{&1, strict(:critical)}) |> Warnings.find()

      assert %{
               kind: :several_active_revisions,
               name: ^name,
               organization_id: nil,
               applies: %{revision: "1"}
             } = warning

      assert Enum.map(warning.rule_sets, & &1.revision) == ["1", "2"]
      assert {warning.term, warning.value} == {name, "shared 1, shared 2"}

      assert Warnings.refusal(warning) ==
               ~s[2 revisions of the rule set "shared" are active ("1", "2"): retire all but one]
    end
  end

  describe "a trial" do
    test "names what its draft would leave to the order, and not what it replaces" do
      org = Ecto.UUID.generate()
      active(org, "a", :tenant_strengthening, strict(:critical))

      other = draft(org, "b", :tenant_strengthening, strict(:low))
      assert [%{rule_id: @rule} = warning] = warnings(org, candidate: other)
      assert names(warning) == ["a", "b"]

      assert {:error, [_refused]} =
               Compiler.compile(organization_id: org, now: @now, candidate: other)

      next = draft(org, "a", :tenant_strengthening, strict(:low), "2")
      assert warnings(org, candidate: next) == []
    end
  end

  describe "a stored bundle" do
    test "compiled before the refusal names what its rule sets left to their order" do
      org = Ecto.UUID.generate()
      a = active(org, "a", :tenant_strengthening, strict(:critical))
      b = active(org, "b", :tenant_strengthening, strict(:low))

      # The manifest of a bundle compiled from both, as a compile wrote it before.
      bundle = %{manifest_revision: "scheme:x;rs:#{a.id},#{b.id}", organization_id: org}

      assert Compiler.bundle_warnings(bundle) == warnings(org)
      assert Compiler.bundle_warnings(%{bundle | organization_id: Ecto.UUID.generate()}) == []
    end

    test "compiled from rule sets that agree names nothing" do
      org = Ecto.UUID.generate()
      active(org, "a", :tenant_strengthening, strict(:critical))

      bundle =
        Domain.compile_policy_bundle!(%{organization_id: org, now: @now}, authorize?: false)

      assert Ash.load!(bundle, :warnings, authorize?: false).warnings == []
    end

    test "of another source names nothing" do
      assert Compiler.bundle_warnings(%{
               manifest_revision: "scheme:X;src:1",
               organization_id: nil
             }) ==
               []
    end
  end
end
