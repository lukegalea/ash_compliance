# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.CompilerOrderTest do
  @moduledoc """
  The same rules always get the same hash: what `AshCompliance.Compiler` makes of an
  organization's rule sets does not follow the order the database returns them in.
  """

  use AshCompliance.DataCase, async: true

  alias AshCompliance.Compiler
  alias AshCompliance.Domain
  alias AshCompliance.RuleSet.Trial
  alias AshCompliance.Test.RuleSets.{GlobalBaseline, TenantStrengthening, TenantSupplement}
  alias AshCompliance.Test.Support
  alias AshRules.Ir.Bundle
  alias AshRules.Ir.FactSchema

  @now ~U[2026-09-17 12:00:00Z]

  # Three sets that declare the fact `status` alike, and describe it differently.
  defp described do
    [
      {"base", :global_mandatory, with_status(GlobalBaseline, [])},
      {"strict", :tenant_strengthening,
       with_status(TenantStrengthening,
         description: "The customer's state",
         source: "crm",
         dependencies: ["owner", "balance"],
         sensitive?: true
       )},
      {"extra", :tenant_supplement,
       with_status(TenantSupplement,
         description: "Another text",
         dependencies: ["reviewed", "owner"],
         tenant_scoped?: true
       )}
    ]
  end

  defp with_status(module, changes) do
    bundle = module.__bundle__()

    facts =
      Enum.map(bundle.fact_schema.facts, fn
        %{name: "status"} = fact -> struct!(fact, changes)
        fact -> fact
      end)

    Bundle.new(bundle.rules, facts)
  end

  defp permutations([]), do: [[]]
  defp permutations(list), do: for(x <- list, rest <- permutations(list -- [x]), do: [x | rest])

  defp draft(org, {name, layer, bundle}, opts \\ []) do
    Support.rule_set_revision(
      organization_id: org,
      name: name,
      revision: opts[:revision] || "1",
      layer: layer,
      combining: opts[:combining] || :deny_overrides,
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

  defp compile(org, opts \\ []),
    do: Compiler.compile([organization_id: org, now: @now] ++ opts)

  # Compiled for a new organization that put `sets` into force in this order.
  defp compiled(sets, opts \\ []) do
    org = Ecto.UUID.generate()
    Enum.each(sets, &(org |> draft(&1, opts) |> activate()))
    {:ok, bundle, lineage} = compile(org)
    {bundle, Enum.map(lineage, &Map.delete(&1, :revision_id))}
  end

  defp status(bundle) do
    {:ok, fact} = FactSchema.fetch(bundle.fact_schema, "status")
    fact
  end

  defp rule(bundle, id), do: Enum.find(bundle.rules, &(&1.id == id))

  describe "the same rule sets" do
    test "have one hash and one lineage, whichever went into force first" do
      compiled = Enum.map(permutations(described()), &compiled/1)

      assert [_one] = compiled |> Enum.map(&Trial.rules_hash(elem(&1, 0))) |> Enum.uniq()
      assert [lineage] = compiled |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
      assert Enum.map(lineage, & &1.source) == ["base", "strict", "extra"]
    end

    test "have the bundle a trial of each of them was measured against" do
      for sets <- permutations(described()), candidate <- sets do
        org = Ecto.UUID.generate()
        for set <- sets, set != candidate, do: org |> draft(set) |> activate()
        draft = draft(org, candidate)

        {:ok, measured, _lineage} = compile(org, candidate: draft)
        activate(draft)
        {:ok, in_force, _lineage} = compile(org)

        assert Trial.rules_hash(measured) == Trial.rules_hash(in_force)
        assert measured.content_hash == in_force.content_hash
      end
    end

    test "have the same bundle when one that is in force is compiled as the candidate" do
      org = Ecto.UUID.generate()
      active = Enum.map(described(), &(org |> draft(&1) |> activate()))
      {:ok, bundle, lineage} = compile(org)

      for candidate <- active do
        assert compile(org, candidate: candidate) == {:ok, bundle, lineage}
      end
    end
  end

  describe "a fact that several rule sets declare" do
    test "is sensitive and tenant-scoped when any of them says so, and has all dependencies" do
      for sets <- permutations(described()) do
        {bundle, _lineage} = compiled(sets)

        assert %{
                 sensitive?: true,
                 tenant_scoped?: true,
                 dependencies: ["balance", "owner", "reviewed"],
                 description: "The customer's state",
                 source: "crm"
               } = status(bundle)
      end
    end

    test "is what they wrote when they agree" do
      set = with_status(GlobalBaseline, description: "One", dependencies: ["reviewed", "owner"])
      other = with_status(TenantStrengthening, dependencies: ["reviewed", "owner"])
      {bundle, _} = compiled([{"a", :global_mandatory, set}])
      {both, _} = compiled([{"b", :tenant_strengthening, other}, {"a", :global_mandatory, set}])

      assert status(bundle) == status(set)
      assert status(both) == status(set)
    end

    test "is refused when they disagree on what decides" do
      set = with_status(TenantStrengthening, missing: :unknown)

      for sets <-
            permutations([
              {"a", :global_mandatory, GlobalBaseline.__bundle__()},
              {"b", :tenant_strengthening, set}
            ]) do
        org = Ecto.UUID.generate()
        Enum.each(sets, &(org |> draft(&1) |> activate()))
        assert {:error, message} = compile(org)
        assert message =~ "conflicting types or absence semantics"
      end
    end
  end

  test "a rule two sets of one layer declare differently is refused, in either order" do
    set = fn severity ->
      bundle = TenantStrengthening.__bundle__()
      Bundle.new(Enum.map(bundle.rules, &%{&1 | severity: severity}), bundle.fact_schema)
    end

    sets = [
      {"a", :tenant_strengthening, set.(:critical)},
      {"b", :tenant_strengthening, set.(:low)}
    ]

    for sets <- permutations(sets) do
      org = Ecto.UUID.generate()
      Enum.each(sets, &(org |> draft(&1) |> activate()))
      assert {:error, [message]} = compile(org)
      assert message =~ ~s(the rule sets "a" and "b" of the layer tenant_strengthening)
    end
  end

  test "a rule two sets of one layer declare alike is the first one's, by name" do
    sets = [
      {"a", :tenant_strengthening, TenantStrengthening.__bundle__()},
      {"b", :tenant_strengthening, TenantStrengthening.__bundle__()}
    ]

    for sets <- permutations(sets) do
      {_bundle, lineage} = compiled(sets)
      assert Enum.map(lineage, &{&1.source, &1.rule_count}) == [{"a", 1}, {"b", 0}]
    end
  end

  test "a shared rule set comes before the organization's own of the same layer" do
    org = Ecto.UUID.generate()
    org |> draft({"a", :tenant_strengthening, TenantStrengthening.__bundle__()}) |> activate()
    nil |> draft({"z", :tenant_strengthening, TenantStrengthening.__bundle__()}) |> activate()

    assert {:ok, _bundle, lineage} = compile(org)
    assert Enum.map(lineage, &{&1.source, &1.rule_count}) == [{"z", 1}, {"a", 0}]
  end

  test "of two replacements of one rule, the one approved last stands" do
    supplement = TenantSupplement.__bundle__()

    replacements =
      for {severity, minute} <- [high: 1, critical: 2] do
        rules = Enum.map(supplement.rules, &%{&1 | severity: severity})

        %{
          kind: :replace,
          rule_id: "kyc.welcome_review",
          reason: "equivalent local control",
          approver: "security-officer",
          requested_by: "ops-engineer",
          approved_at: DateTime.add(@now, minute - 10, :minute),
          scope_subject_type: "team",
          scope_subject_id: to_string(severity),
          replacement_rules_json: AshRules.Ir.encode!(Bundle.new(rules, supplement.fact_schema)),
          compensating_controls: []
        }
      end

    for replacements <- permutations(replacements) do
      org = Ecto.UUID.generate()
      org |> draft({"extra", :tenant_supplement, supplement}) |> activate()

      for attrs <- replacements do
        Domain.create_policy_override!(Map.put(attrs, :organization_id, org),
          as_of: @now,
          authorize?: false
        )
      end

      assert {:ok, bundle, _lineage} = compile(org)
      assert rule(bundle, "kyc.welcome_review").severity == :critical
    end
  end

  test "a profile's operations keep the order they were written in" do
    for {severities, last} <- [{~w(high critical), :critical}, {~w(critical high), :high}] do
      org = Ecto.UUID.generate()

      org
      |> draft({"strict", :tenant_strengthening, TenantStrengthening.__bundle__()})
      |> activate()

      profile =
        Domain.create_profile!(%{organization_id: org, name: "p"}, authorize?: false)

      operations =
        Enum.map(
          severities,
          &%{"op" => "refine", "target" => "acct.balance_frozen", "severity" => &1}
        )

      revision =
        Domain.create_profile_revision!(
          %{profile_id: profile.id, version: "1", operations: operations, content_hash: "h"},
          authorize?: false
        )

      Domain.create_tenant_policy_set!(
        %{organization_id: org, name: "set", profile_revision_ids: [revision.id]},
        authorize?: false
      )

      assert {:ok, bundle, _lineage} = compile(org)
      assert rule(bundle, "acct.balance_frozen").severity == last
    end
  end
end
