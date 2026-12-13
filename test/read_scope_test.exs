# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.ReadScopeTest do
  @moduledoc """
  An actor bound to one organization reads that organization's rows and the shared ones,
  through every read of every resource, when the host names an `AshCompliance.ReadScope`.
  """

  use AshCompliance.DataCase, async: false

  alias AshCompliance.Domain
  alias AshCompliance.Resources

  defmodule ByOrganization do
    @moduledoc false
    @behaviour AshCompliance.ReadScope

    @impl true
    def organization(%{machinery: true}), do: :every
    def organization(%{organization_id: id}), do: {:ok, id}
    def organization(_nobody), do: :none
  end

  # Resources whose `organization_id` may be nil: the row is then every organization's.
  @shareable [
    Resources.Catalog,
    Resources.Control,
    Resources.Profile,
    Resources.ControlMapping,
    Resources.RuleSetRevision
  ]

  @parented [Resources.CatalogVersion, Resources.ControlRevision, Resources.ProfileRevision]

  setup do
    Application.put_env(:ash_compliance, :read_scope, ByOrganization)
    on_exit(fn -> Application.delete_env(:ash_compliance, :read_scope) end)

    a = Ecto.UUID.generate()
    b = Ecto.UUID.generate()

    %{
      a: a,
      b: b,
      reader: %{organization_id: a},
      rows: %{a: rows(a), b: rows(b), shared: shared_rows()}
    }
  end

  defp rows(org) do
    now = DateTime.utc_now()
    n = System.unique_integer([:positive])

    seed = fn resource, attrs -> Ash.Seed.seed!(resource, attrs) end
    own = fn resource, attrs -> seed.(resource, Map.put(attrs, :organization_id, org)) end

    catalog = own.(Resources.Catalog, %{name: "catalog #{n}"})
    control = own.(Resources.Control, %{control_id: "C#{n}", catalog_id: catalog.id})
    profile = own.(Resources.Profile, %{name: "profile #{n}"})

    campaign =
      own.(Resources.AccessReviewCampaign, %{
        name: "review #{n}",
        period: "2026-Q4",
        opened_by: "alice",
        opened_at: now
      })

    [
      catalog,
      control,
      profile,
      campaign,
      own.(Resources.ControlMapping, %{gap: "g#{n}", control_id: "C#{n}"}),
      own.(Resources.RuleSetRevision, rule_set(n)),
      own.(Resources.Finding, %{control_id: "C1", subject_type: "person", subject_id: "s#{n}"}),
      own.(Resources.ComplianceEvaluation, %{
        bundle_hash: "h",
        evaluator: "test",
        outcome: :compliant,
        fact_snapshot_hash: "f",
        evaluated_at: now
      }),
      own.(Resources.PolicyBundle, %{
        rules_json: "{}",
        content_hash: "h#{n}",
        manifest_revision: "1",
        compiler_version: "1"
      }),
      own.(Resources.TenantPolicySet, %{name: "set #{n}"}),
      own.(Resources.EvidenceArtifact, %{
        control_id: "C1",
        hash: "h#{n}",
        media_type: "text/plain",
        collector: "test",
        method: :test,
        collected_at: now
      }),
      seed.(Resources.CatalogVersion, %{catalog_id: catalog.id, version: "1", content_hash: "h"}),
      seed.(Resources.ControlRevision, %{control_id: control.id, version: "1"}),
      seed.(Resources.ProfileRevision, %{profile_id: profile.id, version: "1", content_hash: "h"})
    ]
  end

  defp shared_rows do
    n = System.unique_integer([:positive])
    catalog = Ash.Seed.seed!(Resources.Catalog, %{name: "shared #{n}"})
    control = Ash.Seed.seed!(Resources.Control, %{control_id: "S#{n}"})
    profile = Ash.Seed.seed!(Resources.Profile, %{name: "shared #{n}"})

    [
      catalog,
      control,
      profile,
      Ash.Seed.seed!(Resources.ControlMapping, %{gap: "s#{n}", control_id: "S#{n}"}),
      Ash.Seed.seed!(Resources.RuleSetRevision, rule_set(n)),
      Ash.Seed.seed!(Resources.CatalogVersion, %{
        catalog_id: catalog.id,
        version: "1",
        content_hash: "h"
      }),
      Ash.Seed.seed!(Resources.ControlRevision, %{control_id: control.id, version: "1"}),
      Ash.Seed.seed!(Resources.ProfileRevision, %{
        profile_id: profile.id,
        version: "1",
        content_hash: "h"
      })
    ]
  end

  defp rule_set(n) do
    %{name: "rules #{n}", layer: :tenant_addition, rules_json: "{}", content_hash: "h#{n}"}
  end

  # Whether `actor` reaches `row`. A read that can match nothing is refused outright unless
  # the host sets `:no_filter_static_forbidden_reads?` to false; either way the row stays
  # out of reach.
  defp read?(row, actor) do
    listed? =
      case Ash.read(row.__struct__, actor: actor) do
        {:ok, rows} -> row.id in Enum.map(rows, & &1.id)
        {:error, %Ash.Error.Forbidden{}} -> false
      end

    found? =
      case Ash.get(row.__struct__, row.id, actor: actor, not_found_error?: false) do
        {:ok, found} -> not is_nil(found)
        {:error, %Ash.Error.Forbidden{}} -> false
      end

    assert listed? == found?,
           "#{inspect(row.__struct__)} answers a list and a lookup differently"

    listed?
  end

  test "the fixtures hold a row of every kind of resource the plain read can list", ctx do
    covered = ctx.rows.a |> Enum.map(& &1.__struct__) |> MapSet.new()

    # The four whose rows only their own actions may build carry the same policy, which the
    # next test asserts of every resource.
    built = [
      Resources.AccessReviewRow,
      Resources.AccessReviewDecision,
      Resources.ApprovalAttempt,
      Resources.PolicyOverride
    ]

    assert Domain |> Ash.Domain.Info.resources() |> MapSet.new() ==
             MapSet.union(covered, MapSet.new(built))
  end

  test "every resource carries the check on its reads, and says whose a row is" do
    for resource <- Ash.Domain.Info.resources(Domain) do
      checks =
        for policy <- Ash.Policy.Info.policies(resource),
            policy.bypass? != true,
            %{check_module: AshCompliance.Checks.ReadScope, type: :authorize_if} <-
              policy.policies,
            do: policy

      assert length(checks) == 1, "#{inspect(resource)} does not scope its reads"

      assert Ash.Resource.Info.attribute(resource, :organization_id) || resource in @parented,
             "#{inspect(resource)} does not say whose a row is"
    end
  end

  test "only the shareable resources admit a row of no organization" do
    nullable =
      for resource <- Ash.Domain.Info.resources(Domain),
          match?(
            %{allow_nil?: true},
            Ash.Resource.Info.attribute(resource, :organization_id)
          ),
          do: resource

    assert Enum.sort(nullable) == Enum.sort(@shareable)
  end

  test "an actor reads their organization's rows and no other's", ctx do
    for row <- ctx.rows.a, do: assert(read?(row, ctx.reader), inspect(row.__struct__))
    for row <- ctx.rows.b, do: refute(read?(row, ctx.reader), inspect(row.__struct__))
  end

  test "a shared row is every organization's", ctx do
    for row <- ctx.rows.shared, org <- [ctx.a, ctx.b] do
      assert read?(row, %{organization_id: org}), inspect(row.__struct__)
    end
  end

  test "a read action's own organization argument does not widen it", ctx do
    assert [_] = Domain.findings_for_organization!(ctx.a, actor: ctx.reader)
    assert [] = Domain.findings_for_organization!(ctx.b, actor: ctx.reader)
    assert [] = Domain.evaluations_for_organization!(ctx.b, actor: ctx.reader)
  end

  test "nobody reads nothing, and machinery reads across organizations", ctx do
    for row <- ctx.rows.a ++ ctx.rows.b ++ ctx.rows.shared do
      refute read?(row, nil)
      refute read?(row, %{organization_id: nil})
      assert read?(row, %{machinery: true})
      assert Ash.get!(row.__struct__, row.id, authorize?: false)
    end
  end

  test "with no module configured, reads are open", ctx do
    Application.delete_env(:ash_compliance, :read_scope)
    for row <- ctx.rows.a ++ ctx.rows.b, do: assert(read?(row, nil))
  end
end
