# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.ReadScopeTest do
  @moduledoc """
  An actor bound to one organization reads that organization's rows and the shared ones,
  through every read of every resource, when the host names an `AshCompliance.ReadScope`.
  """

  use AshCompliance.DataCase, async: false

  require Ash.Query

  alias AshCompliance.Domain
  alias AshCompliance.Resources

  defmodule ByOrganization do
    @moduledoc false
    @behaviour AshCompliance.ReadScope

    @impl true
    def organization(%{machinery: true}), do: :every
    def organization(%{answer: answer}), do: answer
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

    # The four whose rows only their own actions may build have their own test below.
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

  test "the rows only their own actions may build are scoped too", ctx do
    for row <- built_rows(ctx.a), do: assert(read?(row, ctx.reader), inspect(row.__struct__))
    for row <- built_rows(ctx.b), do: refute(read?(row, ctx.reader), inspect(row.__struct__))
  end

  test "a child whose parent does not exist is nobody's", ctx do
    orphan =
      Ash.Seed.seed!(Resources.ControlRevision, %{control_id: Ecto.UUID.generate(), version: "1"})

    refute read?(orphan, ctx.reader)
    assert read?(orphan, %{machinery: true})
  end

  describe "other ways to read" do
    test "aggregates and exists across resources count only the actor's rows", ctx do
      gap = find(ctx.rows.b, Resources.ControlMapping).gap
      theirs = Ash.Query.filter(Resources.Finding, organization_id == ^ctx.b)
      across = Ash.Query.filter(Resources.Finding, exists(Resources.ControlMapping, gap == ^gap))

      assert Ash.count!(Resources.Finding, actor: ctx.reader) == 1
      assert Ash.count!(Resources.Finding, actor: %{machinery: true}) == 2
      refute Ash.exists?(theirs, actor: ctx.reader)
      assert Ash.first!(theirs, :subject_id, actor: ctx.reader) == nil
      assert Ash.read!(across, actor: ctx.reader) == []
      assert length(Ash.read!(across, actor: %{machinery: true})) == 2
    end

    test "a read as of another instant is scoped", ctx do
      opts = [actor: ctx.reader, as_of: DateTime.add(DateTime.utc_now(), 60)]
      theirs = find(ctx.rows.b, Resources.ControlRevision).id
      ids = Resources.ControlRevision |> Ash.read!(opts) |> Enum.map(& &1.id)

      assert find(ctx.rows.a, Resources.ControlRevision).id in ids
      refute theirs in ids
    end
  end

  describe "an answer or a setting that is wrong" do
    test "an expression in place of an id does not open the read", ctx do
      # Taken as given, the filter would compare the column with itself, or with whatever
      # the actor carries.
      for answer <- [{:ok, Ash.Expr.ref(:organization_id)}, {:ok, {:_actor, :other}}] do
        actor = %{answer: answer, other: ctx.b}
        for row <- ctx.rows.b, do: refute(read?(row, actor), inspect({answer, row.__struct__}))
      end
    end

    test "an answer outside the type is refused, as `:none` is", ctx do
      wrong = [
        nil,
        true,
        :all,
        ctx.b,
        {:error, :unknown},
        {:ok, nil},
        {:ok, ""},
        {:ok, "not-a-uuid"},
        {:ok, :every},
        {:ok, [ctx.a, ctx.b]},
        {:ok, %{id: ctx.b}}
      ]

      for answer <- [:none | wrong],
          resource <- [Resources.Finding, Resources.Catalog, Resources.ControlRevision] do
        assert {:error, %Ash.Error.Forbidden{}} = Ash.read(resource, actor: %{answer: answer}),
               "#{inspect(answer)} on #{inspect(resource)}"
      end
    end

    test "a setting that is no read scope module raises, and returns no row", ctx do
      for setting <- [
            Not.A.Module,
            AshCompliance.Domain,
            "MyApp.Scope",
            false,
            {ByOrganization, []}
          ] do
        Application.put_env(:ash_compliance, :read_scope, setting)
        assert catch_error(Ash.read(Resources.Finding, actor: ctx.reader)), inspect(setting)
        assert catch_error(Ash.count(Resources.Finding, actor: ctx.reader)), inspect(setting)
      end
    end
  end

  # What the moduledoc tells a host: these are its own to guard.
  describe "what the scope does not cover" do
    test "a write to another organization's row goes through, and returns it", ctx do
      revision = find(ctx.rows.b, Resources.ControlRevision)
      finding = find(ctx.rows.b, Resources.Finding)
      refute read?(revision, ctx.reader)

      assert {:ok, %{status: :withdrawn}} =
               Domain.withdraw_control_revision(revision, actor: ctx.reader)

      grain = Map.take(finding, [:organization_id, :control_id, :subject_type, :subject_id])
      assert {:ok, %{id: id}} = Domain.upsert_finding_grain(grain, actor: ctx.reader)
      assert id == finding.id

      assert {:ok, %{organization_id: org, rules_json: _}} =
               Domain.compile_policy_bundle(%{organization_id: ctx.b}, actor: ctx.reader)

      assert org == ctx.b
    end

    test "a write that finds its rows with a query finds only the actor's", ctx do
      opts = [actor: ctx.reader, strategy: :stream, return_records?: true, return_errors?: true]

      assert %Ash.BulkResult{status: :success, records: records} =
               Ash.bulk_update(Resources.ControlRevision, :withdraw, %{}, opts)

      ids = Enum.map(records, & &1.id)
      assert find(ctx.rows.a, Resources.ControlRevision).id in ids
      refute find(ctx.rows.b, Resources.ControlRevision).id in ids
    end

    test "a row written with no organization is everyone's, whatever it points to", ctx do
      private = find(ctx.rows.b, Resources.Catalog)
      control = Ash.Seed.seed!(Resources.Control, %{control_id: "X", catalog_id: private.id})

      {:ok, imported} =
        AshCompliance.Oscal.import_catalog(
          %{"metadata" => %{"title" => "ours", "version" => "1"}, "groups" => []},
          actor: %{organization_id: ctx.b},
          authorize?: true
        )

      refute read?(private, ctx.reader)
      assert read?(control, ctx.reader)
      assert read?(imported, ctx.reader)
    end
  end

  test "with no module configured, no write asks who the actor is", ctx do
    Application.delete_env(:ash_compliance, :read_scope)
    revision = find(ctx.rows.b, Resources.ControlRevision)
    finding = find(ctx.rows.b, Resources.Finding)
    grain = Map.take(finding, [:organization_id, :control_id, :subject_type, :subject_id])
    bulk = [return_records?: true, return_errors?: true]

    assert {:ok, %{id: id}} = Domain.upsert_finding_grain(grain)
    assert id == finding.id
    assert {:ok, _} = Domain.compile_policy_bundle(%{organization_id: ctx.b})
    assert {:ok, %{status: :withdrawn}} = Domain.withdraw_control_revision(revision)

    assert %{status: :success, records: [_]} =
             Ash.bulk_create([%{name: "bulk"}], Resources.Catalog, :create, bulk)

    assert %{status: :success, records: [_, _, _]} =
             Ash.bulk_update(
               Resources.ControlRevision,
               :withdraw,
               %{},
               [strategy: :stream] ++ bulk
             )
  end

  defp find(rows, resource), do: Enum.find(rows, &is_struct(&1, resource))

  defp built_rows(org) do
    n = System.unique_integer([:positive])
    now = DateTime.utc_now()

    campaign =
      Ash.Seed.seed!(Resources.AccessReviewCampaign, %{
        organization_id: org,
        name: "built #{n}",
        period: "2026-Q4",
        status: :open,
        opened_by: "alice",
        opened_at: now
      })

    row =
      Domain.add_access_review_row!(
        %{organization_id: org, campaign_id: campaign.id, person_key: "p#{n}"},
        authorize?: false
      )

    decision =
      Domain.record_access_review_decision!(
        %{campaign_id: campaign.id, row_id: row.id, reviewer_id: "bob", decision: :keep},
        authorize?: false
      )

    attempt =
      Domain.record_approval_attempt!(
        %{
          organization_id: org,
          process_key: "compliance.access_request",
          subject_id: "s#{n}",
          requester_id: "alice",
          approver_id: "bob",
          delegation_chain: [],
          delegation_recorded?: true
        },
        authorize?: false
      )

    override =
      Domain.create_policy_override!(
        %{
          organization_id: org,
          kind: :waive,
          rule_id: "kyc.review_required",
          reason: "documented operational exception",
          approver: "security-officer",
          requested_by: "ops-engineer",
          approved_at: now,
          starts_at: DateTime.add(now, -60),
          expires_at: DateTime.add(now, 7, :day),
          compensating_controls: ["manual-review"]
        },
        authorize?: false
      )

    [row, decision, attempt, override]
  end
end
