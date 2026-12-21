# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.WriteScopeTest do
  @moduledoc """
  An actor bound to one organization writes that organization's rows and no other, through
  every write of every resource, when the host names an `AshCompliance.WriteScope`.
  """

  # async: false: a test refutes a log line captured with `capture_log`, which another test
  # running at the same time could print.
  use AshCompliance.DataCase, async: false

  require Ash.Expr
  require Ash.Query

  alias Ash.Error.Query.NotFound
  alias AshCompliance.Changes
  alias AshCompliance.Domain
  alias AshCompliance.Resources
  alias AshCompliance.WriteScope
  alias AshCompliance.WriteScope.Refused

  defmodule ByOrganization do
    @moduledoc false
    @behaviour AshCompliance.WriteScope

    @impl true
    def organization(%{machinery: true}), do: :every
    def organization(%{raises: message}), do: raise(message)
    def organization(%{answer: answer}), do: answer
    def organization(%{organization_id: id}), do: {:ok, id}
    def organization(_nobody), do: :none
  end

  @parented [Resources.CatalogVersion, Resources.ControlRevision, Resources.ProfileRevision]
  @declared [Resources.ApprovalAttempt, Resources.PolicyOverride]
  @machinery %{machinery: true}

  setup do
    on_exit(fn ->
      Application.delete_env(:ash_compliance, :write_scope)
      Application.delete_env(:ash_compliance, :read_scope)
    end)

    a = Ecto.UUID.generate()
    b = Ecto.UUID.generate()
    fixtures = %{a: fixtures(a), b: fixtures(b), shared: fixtures(nil)}

    Application.put_env(:ash_compliance, :write_scope, ByOrganization)
    Application.put_env(:ash_compliance, :read_scope, ByOrganization)

    Map.merge(%{a: a, b: b, writer: %{organization_id: a}}, %{rows: fixtures})
  end

  defp n, do: System.unique_integer([:positive])

  # The rows the writes below change or point to, in the state each needs.
  defp fixtures(org) do
    now = DateTime.utc_now()
    seed = &seed/2
    own = fn resource, attrs -> seed.(resource, Map.put(attrs, :organization_id, org)) end
    catalog = own.(Resources.Catalog, %{name: "catalog #{n()}"})
    control = own.(Resources.Control, %{control_id: "C#{n()}", catalog_id: catalog.id})
    profile = own.(Resources.Profile, %{name: "profile #{n()}"})
    rules = fn status -> own.(Resources.RuleSetRevision, rule_set(%{status: status})) end

    shareable = %{
      catalog: catalog,
      catalog_version:
        seed.(Resources.CatalogVersion, %{catalog_id: catalog.id, version: "1", content_hash: "h"}),
      control: control,
      control_revision: seed.(Resources.ControlRevision, %{control_id: control.id, version: "1"}),
      profile: profile,
      profile_revision:
        seed.(Resources.ProfileRevision, %{
          profile_id: profile.id,
          version: "1",
          content_hash: "h"
        }),
      draft: rules.(:draft),
      validated: rules.(:validated),
      approved: rules.(:approved),
      active: rules.(:active)
    }

    if org, do: Map.merge(shareable, owned(own, now)), else: shareable
  end

  # As of an hour ago, for the resources that have periods: their lifecycle writes are made
  # at a whole second, which can be before a row written just now.
  defp seed(resource, attrs) do
    if Ash.Resource.Info.temporal?(resource) do
      action = Ash.Resource.Info.primary_action!(resource, :create).name
      opts = [authorize?: false, as_of: DateTime.add(DateTime.utc_now(), -3600)]

      resource
      |> Ash.Changeset.for_create(action, Map.delete(attrs, :status), opts)
      |> Ash.Changeset.force_change_attributes(attrs)
      |> Ash.create!()
      |> then(&Ash.get!(resource, &1.id, authorize?: false))
    else
      Ash.Seed.seed!(resource, attrs)
    end
  end

  defp owned(own, now) do
    bundle = fn status ->
      own.(Resources.PolicyBundle, %{
        rules_json: rules_json(),
        content_hash: "h#{n()}",
        manifest_revision: "1",
        compiler_version: "1",
        status: status
      })
    end

    campaign = fn ->
      own.(Resources.AccessReviewCampaign, %{
        name: "review #{n()}",
        period: "2026-Q4",
        status: :open,
        opened_by: "alice",
        opened_at: now
      })
    end

    row = fn campaign ->
      Domain.add_access_review_row!(
        %{
          organization_id: campaign.organization_id,
          campaign_id: campaign.id,
          person_key: "p#{n()}"
        },
        authorize?: false
      )
    end

    open = campaign.()
    reviewed = campaign.()
    decided = row.(reviewed)

    Domain.record_access_review_decision!(
      %{campaign_id: reviewed.id, row_id: decided.id, reviewer_id: "bob", decision: :keep},
      authorize?: false
    )

    %{
      compiled: bundle.(:compiled),
      live: bundle.(:active),
      policy_set: own.(Resources.TenantPolicySet, %{name: "set #{n()}"}),
      finding: own.(Resources.Finding, Map.delete(grain(nil), :organization_id)),
      campaign: open,
      row: row.(open),
      reviewed: reviewed
    }
  end

  defp rules_json do
    AshRules.Ir.encode!(AshCompliance.Test.RuleSets.GlobalBaseline.__bundle__())
  end

  defp rule_set(attrs) do
    Map.merge(
      %{
        name: "rules #{n()}",
        revision: "1",
        layer: :tenant_supplement,
        rules_json: rules_json(),
        content_hash: "h#{n()}"
      },
      attrs
    )
  end

  defp grain(org) do
    %{organization_id: org, control_id: "C1", subject_type: "person", subject_id: "s#{n()}"}
  end

  # Every create an actor can reach, with input that is right for `org` and `rows`.
  defp creates(org, rows) do
    now = DateTime.utc_now()
    own = &Map.put(&1, :organization_id, org)

    [
      {Resources.Catalog, :create, own.(%{name: "new #{n()}"})},
      {Resources.CatalogVersion, :create,
       %{catalog_id: rows.catalog.id, version: "v#{n()}", content_hash: "h#{n()}"}},
      {Resources.Control, :create,
       own.(%{control_id: "N#{n()}", catalog_id: rows.catalog.id, title: "t"})},
      {Resources.ControlRevision, :create, %{control_id: rows.control.id, version: "v#{n()}"}},
      {Resources.Profile, :create, own.(%{name: "new #{n()}", catalog_id: rows.catalog.id})},
      {Resources.ProfileRevision, :create,
       %{profile_id: rows.profile.id, version: "v#{n()}", content_hash: "h#{n()}"}},
      {Resources.ControlMapping, :create,
       own.(%{
         gap: "g#{n()}",
         control_id: "C1",
         profile_revision_id: rows.profile_revision.id
       })},
      {Resources.RuleSetRevision, :draft, own.(rule_set(%{}))},
      {Resources.PolicyBundle, :compile, own.(%{label: "l"})},
      {Resources.TenantPolicySet, :create,
       own.(%{
         name: "set #{n()}",
         profile_revision_ids: [rows.profile_revision.id],
         rule_set_revision_ids: [rows.draft.id, rows.approved.id]
       })},
      {Resources.Finding, :upsert_grain, grain(org)},
      {Resources.ComplianceEvaluation, :record,
       own.(%{
         bundle_hash: "h",
         evaluator: "test",
         outcome: :compliant,
         fact_snapshot_hash: "f",
         evaluated_at: now
       })},
      {Resources.EvidenceArtifact, :create,
       own.(%{
         control_id: "C1",
         hash: String.duplicate("a", 64),
         media_type: "text/plain",
         collector: "test",
         method: :test,
         collected_at: now
       })},
      {Resources.AccessReviewCampaign, :open,
       own.(%{
         name: "new #{n()}",
         period: "2026-Q4",
         opened_by: "alice",
         opened_at: now,
         source_ids: ["s"],
         source_results: %{"s" => %{"status" => "ok", "count" => 1}}
       })},
      {Resources.AccessReviewRow, :add,
       own.(%{campaign_id: rows.campaign.id, person_key: "n#{n()}"})},
      {Resources.AccessReviewDecision, :record,
       %{
         campaign_id: rows.campaign.id,
         row_id: rows.row.id,
         reviewer_id: "bob",
         decision: :keep
       }}
    ]
  end

  # Every update an actor can reach, on a row of `rows` that is in the state for it.
  defp updates(rows) do
    [
      {rows.control_revision, :activate, %{}},
      {rows.control_revision, :withdraw, %{}},
      {rows.draft, :validate, %{}},
      {rows.validated, :approve, %{}},
      {rows.approved, :activate, %{}},
      {rows.active, :retire, %{}},
      {rows.draft, :revoke, %{}},
      {rows.compiled, :activate, %{}},
      {rows.live, :retire, %{}},
      {rows.policy_set, :set_active_bundle, %{active_policy_bundle_id: rows.live.id}},
      {rows.policy_set, :set_revisions,
       %{
         profile_revision_ids: [rows.profile_revision.id],
         rule_set_revision_ids: [rows.draft.id]
       }},
      {rows.finding, :apply_projection_ops, %{ops: [{:set, :gap, "g"}]}},
      {rows.reviewed, :close, %{closed_by: "carol"}}
    ]
  end

  defp shared_updates(rows) do
    [
      {rows.control_revision, :activate, %{}},
      {rows.control_revision, :withdraw, %{}},
      {rows.draft, :validate, %{}},
      {rows.validated, :approve, %{}},
      {rows.approved, :activate, %{}},
      {rows.active, :retire, %{}},
      {rows.draft, :revoke, %{}}
    ]
  end

  # Runs one write and leaves the database as it was.
  defp trial(fun) do
    {:error, {:trial, result}} =
      TestRepo.transaction(fn -> TestRepo.rollback({:trial, fun.()}) end)

    result
  end

  # An organization has one policy set, and the fixtures have it.
  defp create_trial(resource, action, attrs, opts) do
    trial(fn ->
      TestRepo.delete_all("ash_compliance_tenant_policy_sets")
      create(resource, action, attrs, opts)
    end)
  end

  defp create(resource, action, attrs, opts),
    do: Ash.create(resource, attrs, [action: action] ++ opts)

  defp update(record, action, attrs, opts),
    do: Ash.update(record, attrs, [action: action] ++ opts)

  defp errors({:error, %{errors: errors}}), do: errors
  defp errors(%Ash.BulkResult{errors: errors}), do: Enum.flat_map(errors, &errors({:error, &1}))

  defp not_found?(result), do: match?([%NotFound{}], errors(result))

  # The functions by which Ash has the database raise an error. A host's ash_postgres
  # migrations install them, and this test database is without.
  defp ash_functions do
    source = AshPostgres.MigrationGenerator.AshFunctions.install(nil)

    for [_, sql] <- Regex.scan(~r/execute\("""\n(.+?)"""\)/s, source), do: TestRepo.query!(sql)
  end

  # What a refusal says, with the id that was asked for taken out of it.
  defp said({:error, error} = result, id) do
    [%NotFound{resource: resource}] = errors(result)
    {resource, error.errors |> hd() |> Exception.message() |> String.replace(id, "ID")}
  end

  defp count(resource), do: Ash.count!(resource, authorize?: false)
  defp stored(record), do: Ash.get!(record.__struct__, record.id, authorize?: false)

  # The row is still as it is in `record`.
  defp same?(record) do
    names = record.__struct__ |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)
    Map.take(stored(record), names) == Map.take(record, names)
  end

  defp write_actions(resource) do
    for %{type: type} = action <- Ash.Resource.Info.actions(resource), type != :read, do: action
  end

  describe "every resource and action" do
    test "is in the tables this file walks" do
      some = Map.new(fixtures(Ecto.UUID.generate()))

      walked =
        for({resource, action, _} <- creates(nil, some), do: {resource, action}) ++
          for {record, action, _} <- updates(some), do: {record.__struct__, action}

      all =
        for resource <- Ash.Domain.Info.resources(Domain),
            resource not in @declared,
            %{name: name} <- write_actions(resource),
            do: {resource, name}

      assert Enum.sort(walked) == Enum.sort(all)
    end

    test "carries the check and the hook, or refuses every actor" do
      for resource <- Ash.Domain.Info.resources(Domain) do
        policies = Ash.Policy.Info.policies(resource)
        checks = for p <- policies, c <- p.policies, do: {c.type, c.check_module}

        if resource in @declared do
          for p <- policies, %{check_module: Ash.Policy.Check.Static} = c <- p.policies do
            assert {c.type, c.check_opts[:result]} == {:authorize_if, false}
          end
        else
          assert {:authorize_if, AshCompliance.Checks.WriteScope} in checks, inspect(resource)
          assert length(checks) == 2, "#{inspect(resource)} has a write check of its own"
        end

        assert [%{on: on}] =
                 resource
                 |> Ash.Resource.Info.changes()
                 |> Enum.filter(&match?({Changes.WriteScope, _}, &1.change))

        assert Enum.sort(on) == [:create, :destroy, :update]
      end
    end

    test "has the hook outermost", ctx do
      for {resource, action, attrs} <- creates(ctx.a, ctx.rows.a) do
        changeset = Ash.Changeset.for_create(resource, action, attrs, actor: ctx.writer)
        assert hd(changeset.around_transaction) == (&Changes.WriteScope.hold/2)
      end

      for {record, action, attrs} <- updates(ctx.rows.a) do
        changeset = Ash.Changeset.for_update(record, action, attrs, actor: ctx.writer)
        assert hd(changeset.around_transaction) == (&Changes.WriteScope.hold/2)
      end
    end

    test "says what each id it takes points to" do
      # Text that names something and is no row's id.
      names = ~w(
        control_id subject_id rule_id rule_ids scope_subject_id correlation_id source_event_id
        source_ids reviewer_id requester_id approver_id organization_id author_ids
      )a

      for resource <- Ash.Domain.Info.resources(Domain), action <- write_actions(resource) do
        references = Changes.WriteScope.reference_fields(resource, action)

        for name <- references do
          assert Changes.WriteScope.reference(name), "#{inspect(resource)}.#{name} is undeclared"
        end

        for field <- Ash.Resource.Info.attributes(resource) ++ action.arguments,
            to_string(field.name) =~ ~r/_ids?$/,
            field.name not in references do
          assert field.name in names, "#{inspect(resource)}.#{field.name} is undeclared"
        end
      end
    end

    test "writes the actor's own rows", ctx do
      for {resource, action, attrs} <- creates(ctx.a, ctx.rows.a) do
        result = create_trial(resource, action, attrs, actor: ctx.writer)
        assert {:ok, row} = result, inspect({resource, action, result})
        if resource not in @parented, do: assert(row.organization_id == ctx.a)
      end

      for {record, action, attrs} <- updates(ctx.rows.a) do
        result = trial(fn -> update(record, action, attrs, actor: ctx.writer) end)
        assert {:ok, _} = result, inspect({record.__struct__, action, result})
      end
    end

    test "takes a new row's organization from the scope when it is left out", ctx do
      for {resource, action, attrs} <- creates(ctx.a, ctx.rows.a), resource not in @parented do
        attrs = Map.delete(attrs, :organization_id)

        assert {:ok, %{organization_id: organization_id}} =
                 create_trial(resource, action, attrs, actor: ctx.writer),
               inspect({resource, action})

        assert organization_id == ctx.a
      end
    end

    test "creates nothing in another organization", ctx do
      for {resource, action, attrs} <- creates(ctx.b, ctx.rows.b) do
        before = count(resource)
        result = create(resource, action, attrs, actor: ctx.writer)

        # Refused for the organization it names, or for a parent that is not there.
        assert match?({:error, %Ash.Error.Forbidden{}}, result) or not_found?(result),
               inspect({resource, action, result})

        assert count(resource) == before
      end
    end

    test "creates nothing for everyone", ctx do
      for {resource, action, attrs} <- creates(nil, ctx.rows.a), resource not in @parented do
        # A decision takes no organization at all.
        if Map.has_key?(attrs, :organization_id) do
          assert {:error, _} = create(resource, action, attrs, actor: ctx.writer)
        end
      end

      for resource <- [
            Resources.Catalog,
            Resources.Control,
            Resources.Profile,
            Resources.ControlMapping,
            Resources.RuleSetRevision
          ] do
        {_, action, attrs} = List.keyfind(creates(nil, ctx.rows.a), resource, 0)

        assert {:error, %Ash.Error.Forbidden{}} =
                 create(resource, action, attrs, actor: ctx.writer)
      end
    end

    test "changes no other organization's row, and says it is not there", ctx do
      for read_scope <- [ByOrganization, nil], {record, action, attrs} <- updates(ctx.rows.b) do
        Application.put_env(:ash_compliance, :read_scope, read_scope)
        gone = Map.put(record, :id, Ecto.UUID.generate())
        theirs = update(record, action, attrs, actor: ctx.writer)
        nobodys = update(gone, action, attrs, actor: ctx.writer)

        assert not_found?(theirs), inspect({record.__struct__, action, theirs})
        assert said(theirs, record.id) == said(nobodys, gone.id)
        assert same?(record)
      end
    end

    # The interfaces take an id in place of a record, and Ash then asks for the row first.
    test "called with an id, says another organization's row is not there", ctx do
      ash_functions()

      interfaces =
        for reference <- Ash.Domain.Info.resource_references(Domain),
            interface <- reference.definitions,
            into: %{},
            do: {{reference.resource, interface.action}, interface}

      earlier = DateTime.add(DateTime.utc_now(), -1800)

      for write_scope <- [ByOrganization, nil],
          {record, action, attrs} <- updates(ctx.rows.b),
          as_of <- [[], [as_of: earlier]],
          as_of == [] or Ash.Resource.Info.temporal?(record.__struct__) do
        Application.put_env(:ash_compliance, :write_scope, write_scope)
        %{name: name, args: args} = Map.fetch!(interfaces, {record.__struct__, action})
        {args, attrs} = Map.split(attrs, args || [])

        write = fn id ->
          apply(Domain, name, [id] ++ Map.values(args) ++ [attrs, [actor: ctx.writer] ++ as_of])
        end

        nobodys = Ecto.UUID.generate()
        theirs = write.(record.id)
        assert not_found?(theirs), inspect({name, as_of, theirs})
        assert said(theirs, record.id) == said(write.(nobodys), nobodys)
        assert same?(record)
      end

      Application.put_env(:ash_compliance, :write_scope, ByOrganization)
      assert {:ok, _} = Domain.validate_rule_set_revision(ctx.rows.a.draft.id, actor: ctx.writer)
    end

    test "changes no shared row, nor adds to one", ctx do
      for {record, action, attrs} <- shared_updates(ctx.rows.shared) do
        assert [%Refused{}] = errors(update(record, action, attrs, actor: ctx.writer))
        assert {:ok, _} = trial(fn -> update(record, action, attrs, actor: @machinery) end)
      end

      for {resource, action, attrs} <- creates(nil, Map.merge(ctx.rows.a, ctx.rows.shared)),
          resource in @parented do
        assert [%Refused{}] = errors(create(resource, action, attrs, actor: ctx.writer))
        assert {:ok, _} = create_trial(resource, action, attrs, actor: @machinery)
      end
    end

    test "refuses an actor with no organization, and nobody", ctx do
      for actor <- [nil, %{}, %{organization_id: nil}, %{answer: :none}] do
        for {resource, action, attrs} <- creates(ctx.a, ctx.rows.a) do
          assert {:error, %Ash.Error.Forbidden{}} = create(resource, action, attrs, actor: actor)
        end

        for {record, action, attrs} <- updates(ctx.rows.a) do
          assert {:error, %Ash.Error.Forbidden{}} = update(record, action, attrs, actor: actor)
        end
      end
    end

    test "is open to machinery, by its answer or by the call", ctx do
      for org <- [:a, :b], opts <- [[actor: @machinery], [authorize?: false]] do
        for {resource, action, attrs} <- creates(ctx[org], ctx.rows[org]) do
          assert {:ok, _} = create_trial(resource, action, attrs, opts)
        end

        for {record, action, attrs} <- updates(ctx.rows[org]) do
          assert {:ok, _} = trial(fn -> update(record, action, attrs, opts) end)
        end
      end
    end

    test "answers `Ash.can?` the same way", ctx do
      for {resource, action, attrs} <- creates(ctx.a, ctx.rows.a) do
        assert Ash.can?({resource, action, attrs}, ctx.writer)
        refute Ash.can?({resource, action, attrs}, nil)
      end

      for {resource, action, attrs} <- creates(ctx.b, ctx.rows.b), attrs[:organization_id] do
        refute Ash.can?({resource, action, attrs}, ctx.writer), inspect({resource, action})
      end

      for {record, action, attrs} <- updates(ctx.rows.a) do
        assert Ash.can?({record, action, attrs}, ctx.writer), inspect({record.__struct__, action})
      end

      for {record, action, attrs} <- updates(ctx.rows.b) ++ shared_updates(ctx.rows.shared) do
        refute Ash.can?({record, action, attrs}, ctx.writer), inspect({record.__struct__, action})
      end
    end

    test "asks nobody when no scope is configured", ctx do
      Application.delete_env(:ash_compliance, :write_scope)

      for {resource, action, attrs} <- creates(ctx.b, ctx.rows.b) do
        assert Ash.Changeset.for_create(resource, action, attrs).around_transaction == []
        assert {:ok, _} = create_trial(resource, action, attrs, actor: ctx.writer)
        assert {:ok, _} = create_trial(resource, action, attrs, [])
      end

      for {record, action, attrs} <- updates(ctx.rows.b) do
        refute Changes.WriteScope.attached?(Ash.Changeset.for_update(record, action, attrs))
        assert {:ok, _} = trial(fn -> update(record, action, attrs, actor: ctx.writer) end)
        assert {:ok, _} = trial(fn -> update(record, action, attrs, []) end)
      end
    end
  end

  describe "a reference" do
    # Every write that takes the id of another row, as {id the fixtures hold, write}.
    defp pointing(ctx) do
      create = fn resource, action, attrs ->
        create(resource, action, attrs, actor: ctx.writer)
      end

      first = &create_trial(Resources.TenantPolicySet, :create, &1, actor: ctx.writer)
      change = fn record, action, attrs -> update(record, action, attrs, actor: ctx.writer) end
      row = ctx.rows.a.row
      campaign = ctx.rows.a.campaign

      [
        {:catalog,
         &create.(Resources.Control, :create, %{control_id: "R#{n()}", catalog_id: &1})},
        {:catalog, &create.(Resources.Profile, :create, %{name: "r#{n()}", catalog_id: &1})},
        {:catalog,
         &create.(Resources.CatalogVersion, :create, %{
           catalog_id: &1,
           version: "r",
           content_hash: "r"
         })},
        {:control, &create.(Resources.ControlRevision, :create, %{control_id: &1, version: "r"})},
        {:profile,
         &create.(Resources.ProfileRevision, :create, %{
           profile_id: &1,
           version: "r",
           content_hash: "r"
         })},
        {:profile_revision,
         &create.(Resources.ControlMapping, :create, %{
           gap: "r#{n()}",
           control_id: "C1",
           profile_revision_id: &1
         })},
        {:profile_revision, &first.(%{name: "r", profile_revision_ids: [&1]})},
        {:draft, &first.(%{name: "r", rule_set_revision_ids: [&1]})},
        {:draft, &create.(Resources.RuleSetRevision, :draft, rule_set(%{based_on_id: &1}))},
        {:profile_revision,
         &change.(ctx.rows.a.policy_set, :set_revisions, %{profile_revision_ids: [&1]})},
        {:draft,
         &change.(ctx.rows.a.policy_set, :set_revisions, %{
           rule_set_revision_ids: [ctx.rows.a.draft.id, &1]
         })},
        {:live,
         &change.(ctx.rows.a.policy_set, :set_active_bundle, %{active_policy_bundle_id: &1})},
        {:compiled,
         &change.(ctx.rows.a.policy_set, :set_active_bundle, %{active_policy_bundle_id: &1})},
        {:campaign,
         &create.(Resources.AccessReviewRow, :add, %{campaign_id: &1, person_key: "r"})},
        {:campaign,
         &create.(Resources.AccessReviewDecision, :record, %{
           campaign_id: &1,
           row_id: row.id,
           reviewer_id: "bob",
           decision: :keep
         })},
        {:row,
         &create.(Resources.AccessReviewDecision, :record, %{
           campaign_id: campaign.id,
           row_id: &1,
           reviewer_id: "bob",
           decision: :keep
         })}
      ]
    end

    test "to another organization's row reads as one to no row", ctx do
      for {{key, write}, index} <- Enum.with_index(pointing(ctx)) do
        theirs = ctx.rows.b[key].id
        nobodys = Ecto.UUID.generate()

        assert said(write.(theirs), theirs) == said(write.(nobodys), nobodys),
               inspect({key, index})
      end
    end

    test "to a shared row is allowed, and nothing is added to the shared row", ctx do
      adding = [:control, :profile]

      for {key, write} <- pointing(ctx), shared = ctx.rows.shared[key], key not in adding do
        case trial(fn -> write.(shared.id) end) do
          {:ok, _} -> :ok
          refused -> assert [%Refused{resource: Resources.CatalogVersion}] = errors(refused)
        end
      end

      for {key, write} <- pointing(ctx), key in adding do
        assert [%Refused{}] = errors(write.(ctx.rows.shared[key].id))
      end
    end

    test "to a version whose parent is gone is to no row", ctx do
      orphan =
        Ash.Seed.seed!(Resources.ProfileRevision, %{
          profile_id: Ecto.UUID.generate(),
          version: "1",
          content_hash: "h"
        })

      attrs = %{gap: "o", control_id: "C1", profile_revision_id: orphan.id}

      assert not_found?(create(Resources.ControlMapping, :create, attrs, actor: ctx.writer))
    end

    test "is looked for at the write's instant and now", ctx do
      later = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)
      earlier = DateTime.add(later, -7 * 24 * 3600)
      rules = rule_set(%{organization_id: ctx.a})
      future = Domain.draft_rule_set_revision!(rules, actor: ctx.writer, as_of: later)

      for {instant, revision} <- [{later, future}, {earlier, ctx.rows.a.draft}] do
        assert {:ok, _} =
                 create_trial(
                   Resources.TenantPolicySet,
                   :create,
                   %{name: "then", rule_set_revision_ids: [revision.id]},
                   actor: ctx.writer,
                   as_of: instant
                 )
      end

      assert not_found?(
               create_trial(
                 Resources.TenantPolicySet,
                 :create,
                 %{name: "now", rule_set_revision_ids: [future.id]},
                 actor: ctx.writer
               )
             )
    end
  end

  describe "other ways to write" do
    defp bulk(ctx, more),
      do: [actor: ctx.writer, return_records?: true, return_errors?: true] ++ more

    test "a bulk create is held row by row", ctx do
      inputs = [%{name: "one"}, %{name: "two", organization_id: ctx.b}, %{name: "three"}]
      result = Ash.bulk_create(inputs, Resources.Catalog, :create, bulk(ctx, sorted?: true))

      assert %{status: :partial_success, records: [one, three], error_count: 1} = result
      assert {one.name, three.name} == {"one", "three"}
      assert [one.organization_id, three.organization_id] == [ctx.a, ctx.a]

      bulk_create = fn {resource, action, attrs} ->
        # Ash asks this of a bulk upsert.
        upsert = if action == :upsert_grain, do: [upsert_fields: [:updated_at]], else: []
        Ash.bulk_create([attrs], resource, action, bulk(ctx, upsert))
      end

      for {resource, action, _} = write <- creates(ctx.b, ctx.rows.b) do
        before = count(resource)
        assert %{status: :error, records: records} = bulk_create.(write)
        assert records in [nil, []], inspect({resource, action})
        assert count(resource) == before
      end

      for {resource, action, _} = write <- creates(ctx.a, ctx.rows.a) do
        result =
          trial(fn ->
            TestRepo.delete_all("ash_compliance_tenant_policy_sets")
            bulk_create.(write)
          end)

        assert %{status: :success, records: [_]} = result, inspect({resource, action})
      end
    end

    test "a bulk update of records or of a query changes only the actor's", ctx do
      for {record, action, attrs} <- updates(ctx.rows.b),
          strategy <- [:stream, :atomic, :atomic_batches],
          source <- [[record], Ash.Query.filter(record.__struct__, id == ^record.id)] do
        result = Ash.bulk_update(source, action, attrs, bulk(ctx, strategy: strategy))
        assert result.records in [nil, []], inspect({record.__struct__, action, strategy})

        assert same?(record)
      end

      for {record, action, attrs} <- updates(ctx.rows.a),
          source <- [[record], Ash.Query.filter(record.__struct__, id == ^record.id)] do
        assert %{status: :success, records: [_]} =
                 trial(fn ->
                   Ash.bulk_update(source, action, attrs, bulk(ctx, strategy: :stream))
                 end)
      end
    end

    test "an atomic bulk update is refused under the scope, and runs without one", ctx do
      opts = [strategy: :atomic, return_errors?: true]
      query = Ash.Query.filter(Resources.Finding, id == ^ctx.rows.a.finding.id)
      ops = %{ops: [{:set, :gap, "g"}]}
      run = &Ash.bulk_update(query, :apply_projection_ops, ops, opts ++ &1)
      open = trial(fn -> run.(actor: @machinery) end)

      assert %{status: :error} = run.(actor: ctx.writer)

      Application.delete_env(:ash_compliance, :write_scope)
      assert trial(fn -> run.(actor: @machinery) end).status == open.status
    end

    test "update_many is held too", ctx do
      for strategy <- [:atomic, :atomic_batches, :stream] do
        result =
          Ash.update_many(
            [{ctx.rows.b.control_revision, %{}}],
            Resources.ControlRevision,
            :withdraw,
            bulk(ctx, strategy: strategy)
          )

        assert result.records in [nil, []]
        assert stored(ctx.rows.b.control_revision).status == :draft
      end
    end

    test "an upsert must match on the organization", ctx do
      theirs = ctx.rows.b.catalog
      upsert = [upsert?: true, upsert_fields: [:organization_id, :name], actor: ctx.writer]

      taken =
        Resources.Catalog
        |> Ash.Changeset.for_create(:create, %{name: "taken"}, actor: ctx.writer)
        |> Ash.Changeset.force_change_attribute(:id, theirs.id)

      assert [%Refused{}] = errors(Ash.create(taken, upsert))
      assert stored(theirs).organization_id == ctx.b

      own = ctx.rows.a.catalog
      by_name = [upsert_identity: :unique_name_per_org] ++ upsert
      assert {:ok, %{id: id}} = Ash.create(Resources.Catalog, %{name: own.name}, by_name)
      assert id == own.id

      # The same name in another organization is another row.
      assert {:ok, %{id: id}} = Ash.create(Resources.Catalog, %{name: theirs.name}, by_name)
      refute id == theirs.id
      assert stored(theirs).organization_id == ctx.b
    end

    test "no row is given an id, whatever an upsert matches on", ctx do
      theirs = ctx.rows.b.catalog.id

      for id <- [theirs, Ecto.UUID.generate()],
          opts <- [[], [upsert?: true, upsert_identity: :unique_name_per_org]] do
        result =
          Resources.Catalog
          |> Ash.Changeset.for_create(:create, %{name: "id"}, actor: ctx.writer)
          |> Ash.Changeset.force_change_attribute(:id, id)
          |> Ash.create([upsert_fields: [:name]] ++ opts)

        assert [%Refused{}] = errors(result)
      end

      for id <- [ctx.rows.b.finding.id, Ecto.UUID.generate()], op <- [:set, :max] do
        ops = [{op, :id, id}]
        result = Domain.apply_finding_ops(ctx.rows.a.finding, ops, actor: ctx.writer)
        assert [%Refused{}] = errors(result), inspect(op)
      end
    end

    test "a bulk create gives a new row a new id, whatever a step sets", ctx do
      for rows <- [ctx.rows.b, ctx.rows.shared],
          opts <- [[], [upsert?: true, upsert_fields: [:organization_id, :name]]] do
        taken = rows.catalog
        set = &Ash.Changeset.force_change_attribute(&1, :id, taken.id)

        create = fn step ->
          Ash.bulk_create(
            [%{name: "bulk #{n()}"}],
            Resources.Catalog,
            :create,
            bulk(ctx, [transform_changeset: step] ++ opts)
          )
        end

        assert %{status: :success, records: [%{id: id, organization_id: org}]} = create.(set)
        refute id == taken.id
        assert org == ctx.a
        assert same?(taken)

        # After the first check, and before the second.
        assert [%Refused{}] = errors(create.(&Ash.Changeset.before_transaction(&1, set)))
        assert same?(taken)
      end
    end

    test "the finding at another organization's grain is not returned", ctx do
      fields = [:organization_id, :control_id, :subject_type, :subject_id]
      grain = Map.take(ctx.rows.b.finding, fields)

      assert {:error, %Ash.Error.Forbidden{}} =
               Domain.upsert_finding_grain(grain, actor: ctx.writer)

      assert {:ok, ours} =
               Domain.upsert_finding_grain(Map.delete(grain, :organization_id),
                 actor: ctx.writer
               )

      assert ours.organization_id == ctx.a
      refute ours.id == ctx.rows.b.finding.id
    end

    test "a projection op cannot move a finding, by value or by expression", ctx do
      finding = ctx.rows.a.finding

      for op <- [
            {:set, :organization_id, ctx.b},
            {:set, :organization_id, nil},
            {:max, :organization_id, ctx.b}
          ] do
        assert [%Refused{}] =
                 errors(Domain.apply_finding_ops(finding, [op], actor: ctx.writer)),
               inspect(op)

        assert stored(finding).organization_id == ctx.a
      end
    end

    test "a relationship is not managed through the package's actions", ctx do
      theirs = ctx.rows.b.campaign

      changeset =
        Resources.AccessReviewRow
        |> Ash.Changeset.for_create(:add, %{campaign_id: ctx.rows.a.campaign.id, person_key: "m"},
          actor: ctx.writer
        )
        |> Ash.Changeset.manage_relationship(:campaign, theirs, type: :append_and_remove)

      before = count(Resources.AccessReviewRow)
      assert [%Refused{}] = errors(Ash.create(changeset))
      assert count(Resources.AccessReviewRow) == before
    end

    test "a write nested in another action is the same write", ctx do
      nested = fn organization_id ->
        Resources.Catalog
        |> Ash.Changeset.for_create(:create, %{name: "outer #{n()}"}, actor: ctx.writer)
        |> Ash.Changeset.after_action(fn _changeset, catalog ->
          case Domain.create_profile(%{name: "inner", organization_id: organization_id},
                 actor: ctx.writer
               ) do
            {:ok, _} -> {:ok, catalog}
            error -> error
          end
        end)
        |> Ash.create()
      end

      before = count(Resources.Catalog)
      assert {:error, %Ash.Error.Forbidden{}} = nested.(ctx.b)
      assert count(Resources.Catalog) == before
      assert {:ok, _} = nested.(ctx.a)
    end

    test "a write inside a caller's transaction says nothing about hooks", ctx do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Ash.transact(Resources.Catalog, fn ->
            Domain.create_catalog!(%{name: "inside"}, actor: ctx.writer)
          end)
        end)

      refute log =~ "around_transaction"
    end

    test "a generic action is refused for an actor bound to one organization", ctx do
      input = %Ash.ActionInput{resource: Resources.Catalog, action: %{type: :action}}
      authorizer = %{subject: input, resource: Resources.Catalog}

      assert AshCompliance.Checks.WriteScope.filter(ctx.writer, authorizer, []) == false
      assert AshCompliance.Checks.WriteScope.filter(nil, authorizer, []) == false
      assert AshCompliance.Checks.WriteScope.filter(@machinery, authorizer, []) == true
    end
  end

  describe "what the action runs with" do
    test "the record in hand does not say whose the row is", ctx do
      forged = %{ctx.rows.b.approved | organization_id: ctx.a}
      assert not_found?(Domain.activate_rule_set_revision(forged, actor: ctx.writer))

      forged = %{ctx.rows.b.control_revision | control_id: ctx.rows.a.control.id}
      assert not_found?(Domain.withdraw_control_revision(forged, actor: ctx.writer))
      assert stored(ctx.rows.b.control_revision).status == :draft
    end

    test "the action's steps work on the row as it is stored", ctx do
      theirs = ctx.rows.b.active
      forged = %{ctx.rows.a.approved | organization_id: ctx.b, name: theirs.name}

      assert {:ok, %{organization_id: org, name: name}} =
               Domain.activate_rule_set_revision(forged, actor: ctx.writer)

      assert {org, name} == {ctx.a, ctx.rows.a.approved.name}
      assert stored(theirs).status == :active

      forged = %{ctx.rows.a.reviewed | organization_id: ctx.b}
      attempts = &Domain.approval_attempts_for_organization!(&1, authorize?: false)

      before = {attempts.(ctx.a), attempts.(ctx.b)}

      for closed_by <- [forged.opened_by, "carol"] do
        Domain.close_access_review_campaign(forged, %{closed_by: closed_by}, actor: ctx.writer)
      end

      assert length(attempts.(ctx.a)) == length(elem(before, 0)) + 2
      assert attempts.(ctx.b) == elem(before, 1)
    end

    test "what a caller put on the record stays on it", ctx do
      draft = Ash.Resource.put_metadata(ctx.rows.a.draft, :note, "mine")
      assert {:ok, updated} = Domain.validate_rule_set_revision(draft, actor: ctx.writer)
      assert updated.__metadata__.note == "mine"
    end

    test "the actor is the one the action runs with", ctx do
      built = fn opts ->
        Ash.Changeset.for_create(Resources.Catalog, :create, %{name: "b"}, opts)
      end

      assert {:ok, %{organization_id: org}} =
               trial(fn -> Ash.create(built.([]), actor: ctx.writer) end)

      assert org == ctx.a
      assert {:error, %Ash.Error.Forbidden{}} = Ash.create(built.(actor: ctx.writer), actor: nil)

      # It took the first actor's organization when it was built.
      other = %{organization_id: ctx.b}

      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.create(built.(actor: ctx.writer), actor: other)
    end

    test "a changeset built outside the scope does not run inside it", ctx do
      attrs = %{name: "outside"}

      for actor <- [ctx.writer, nil] do
        built = Ash.Changeset.for_create(Resources.Catalog, :create, attrs, authorize?: false)

        assert {:error, %Ash.Error.Forbidden{}} =
                 Ash.create(built, actor: actor, authorize?: true)
      end

      Application.delete_env(:ash_compliance, :write_scope)
      built = Ash.Changeset.for_create(Resources.Catalog, :create, attrs)
      Application.put_env(:ash_compliance, :write_scope, ByOrganization)
      assert {:error, %Ash.Error.Forbidden{}} = Ash.create(built, actor: ctx.writer)
    end

    # The policy refuses these first, or nothing in the package can build them yet.
    test "the hook stands without the policy", ctx do
      hold = fn context ->
        Resources.Catalog
        |> Ash.Changeset.for_create(:create, %{name: "h"}, actor: ctx.writer)
        |> Ash.Changeset.set_context(%{private: context})
        |> Changes.WriteScope.hold(fn _changeset -> :ran end)
      end

      assert hold.(%{}) == :ran
      assert hold.(%{authorize?: false, actor: nil}) == :ran
      assert {:error, %Refused{}} = hold.(%{actor: nil})
      assert {:error, %Refused{}} = hold.(%{actor: %{organization_id: ctx.b}})
      assert {:error, %Refused{}} = hold.(%{upsert_identity: :one_that_names_no_organization})
    end

    test "input cannot carry the machinery's option", ctx do
      for key <- [:authorize?, "authorize?", :actor, "context"] do
        attrs = %{:name => "k", :organization_id => ctx.b, key => false}
        assert {:error, _} = Domain.create_catalog(attrs, actor: ctx.writer)
      end
    end

    test "a field a later step sets is held too", ctx do
      steps = [
        {&Ash.Changeset.force_change_attribute(&1, :organization_id, ctx.b), Refused},
        {&Ash.Changeset.force_change_attribute(&1, :catalog_id, ctx.rows.b.catalog.id), NotFound},
        {&Ash.Changeset.atomic_update(
           &1,
           :organization_id,
           Ash.Expr.expr(fragment("?::uuid", ^ctx.b))
         ), Refused},
        {&Ash.Changeset.atomic_set(
           &1,
           :organization_id,
           Ash.Expr.expr(fragment("?::uuid", ^ctx.b))
         ), Refused}
      ]

      for {step, error} <- steps do
        # Before the transaction: after the first check, and before the second.
        result =
          Resources.Control
          |> Ash.Changeset.for_create(:create, %{control_id: "L#{n()}"}, actor: ctx.writer)
          |> Ash.Changeset.before_transaction(step)
          |> Ash.create()

        assert [%{__struct__: ^error}] = errors(result)
      end
    end
  end

  describe "the package's own flows" do
    test "activating another organization's revision retires nothing of theirs", ctx do
      name = ctx.rows.b.active.name

      next =
        seed(
          Resources.RuleSetRevision,
          rule_set(%{organization_id: ctx.b, name: name, revision: "2", status: :approved})
        )

      assert not_found?(Domain.activate_rule_set_revision(next, actor: ctx.writer))
      assert stored(ctx.rows.b.active).status == :active

      assert {:ok, _} =
               Domain.activate_rule_set_revision(next, actor: %{organization_id: ctx.b})

      assert stored(ctx.rows.b.active).status == :retired
    end

    test "a refused sign-off is put on record only in the actor's organization", ctx do
      attempts = fn -> count(Resources.ApprovalAttempt) end
      before = attempts.()

      decide = fn rows ->
        AshCompliance.AccessReview.decide(rows.row.id, rows.row.person_key, :keep, nil, [],
          actor: ctx.writer,
          authorize?: true
        )
      end

      assert not_found?(decide.(ctx.rows.b))

      assert not_found?(
               Domain.close_access_review_campaign(
                 ctx.rows.b.reviewed,
                 %{closed_by: ctx.rows.b.reviewed.opened_by},
                 actor: ctx.writer
               )
             )

      assert attempts.() == before
      assert {:error, _} = decide.(ctx.rows.a)
      assert attempts.() == before + 1
    end

    test "a decision on another organization's row says the row is not there", ctx do
      opts = [actor: ctx.writer, authorize?: true]
      decide = &AshCompliance.AccessReview.decide(&1, "bob", :keep, nil, [], opts)
      theirs = ctx.rows.b.row.id
      nobodys = Ecto.UUID.generate()

      [said_of_theirs, said_of_nobodys] =
        for id <- [theirs, nobodys] do
          assert {:error, %Ash.Error.Invalid{} = error} = decide.(id)
          refute Exception.message(error) =~ ctx.rows.b.campaign.id
          [%NotFound{} = not_found] = error.errors
          not_found |> Exception.message() |> String.replace(id, "ID")
        end

      assert said_of_theirs == said_of_nobodys
      assert {:ok, _} = decide.(ctx.rows.a.row.id)
    end

    test "a review is opened, decided and closed by its own organization", ctx do
      opts = [actor: ctx.writer, authorize?: true]
      sources = [AshCompliance.Test.ReviewSources.App]
      attrs = %{name: "ours", period: "2026-Q4", opened_by: "alice"}

      assert {:error, _} = AshCompliance.AccessReview.open(ctx.b, attrs, sources, opts)
      assert {:ok, campaign} = AshCompliance.AccessReview.open(ctx.a, attrs, sources, opts)
      rows = Domain.access_review_rows_for_campaign!(campaign.id, opts)
      assert rows != []

      for row <- rows do
        assert {:ok, _} =
                 AshCompliance.AccessReview.decide(row.id, "zoe", :keep, "ok", [], opts)
      end

      assert {:ok, %{artifacts: [_ | _] = artifacts}} =
               AshCompliance.AccessReview.close(
                 campaign.id,
                 "carol",
                 [collector: "process:compliance.effective_access_review"] ++ opts
               )

      assert Enum.all?(artifacts, &(&1.organization_id == ctx.a))
    end

    test "an import is the actor's organization's, named or not", ctx do
      document = fn version ->
        %{
          "metadata" => %{"title" => "ours", "version" => version},
          "groups" => [
            %{"id" => "g", "title" => "G", "controls" => [%{"id" => "x-1", "title" => "X"}]}
          ]
        }
      end

      import_catalog = &AshCompliance.Oscal.import_catalog(document.(&1), &2)
      scoped = [actor: ctx.writer, authorize?: true]

      assert {:ok, %{organization_id: org} = catalog} = import_catalog.("1", scoped)
      assert org == ctx.a
      assert [%{organization_id: ^org}] = Domain.controls_for_catalog!(catalog.id, scoped)
      assert {:ok, %{id: id}} = import_catalog.("2", scoped)
      assert id == catalog.id

      for organization_id <- [ctx.b, nil] do
        assert {:error, _} = import_catalog.("1", [organization_id: organization_id] ++ scoped)
      end

      # Without the scope's say, leaving it out still publishes to everyone.
      assert {:ok, %{organization_id: nil}} = import_catalog.("1", [])
    end

    test "a bundle is compiled from the organization the scope gives", ctx do
      compiled = fn attrs, actor ->
        trial(fn -> Domain.compile_policy_bundle!(attrs, actor: actor) end)
      end

      # A rule only this organization has.
      seed(
        Resources.RuleSetRevision,
        rule_set(%{
          organization_id: ctx.a,
          status: :active,
          rules_json:
            AshRules.Ir.encode!(AshCompliance.Test.RuleSets.TenantStrengthening.__bundle__())
        })
      )

      left_out = compiled.(%{}, ctx.writer)
      named = compiled.(%{organization_id: ctx.a}, @machinery)
      another = compiled.(%{organization_id: ctx.b}, @machinery)

      assert left_out.organization_id == ctx.a
      assert left_out.content_hash == named.content_hash
      refute left_out.content_hash == another.content_hash
    end
  end

  describe "an answer or a setting that is wrong" do
    test "an answer outside the type is refused, as `:none` is", ctx do
      wrong = [
        nil,
        true,
        :all,
        ctx.a,
        {:error, :unknown},
        {:ok, nil},
        {:ok, ""},
        {:ok, "not-a-uuid"},
        {:ok, :every},
        {:ok, [ctx.a, ctx.b]},
        {:ok, Ash.Expr.ref(:organization_id)},
        {:ok, {:_actor, :other}}
      ]

      for answer <- [:none | wrong] do
        actor = %{answer: answer, other: ctx.a}
        assert WriteScope.organization(actor) == :none

        assert {:error, %Ash.Error.Forbidden{}} =
                 Domain.create_catalog(%{name: "w", organization_id: ctx.a}, actor: actor)

        assert {:error, %Ash.Error.Forbidden{}} =
                 Domain.withdraw_control_revision(ctx.rows.a.control_revision, actor: actor)
      end
    end

    test "a callback that raises, or a setting that is no module, writes nothing", ctx do
      before = count(Resources.Catalog)
      write = fn actor -> Domain.create_catalog(%{name: "r"}, actor: actor) end
      change = &Domain.withdraw_control_revision(ctx.rows.a.control_revision, actor: &1)

      assert catch_error(write.(%{raises: "boom"}))
      assert catch_error(change.(%{raises: "boom"}))

      for setting <- [Not.A.Module, AshCompliance.Domain, "MyApp.Scope", false] do
        Application.put_env(:ash_compliance, :write_scope, setting)
        assert catch_error(write.(ctx.writer)), inspect(setting)
        assert catch_error(change.(ctx.writer)), inspect(setting)
      end

      assert count(Resources.Catalog) == before
      assert stored(ctx.rows.a.control_revision).status == :draft
    end

    test "the two records of approval refuse every actor still", ctx do
      attempt = %{
        organization_id: ctx.a,
        process_key: "compliance.access_request",
        subject_id: "s",
        requester_id: "alice",
        approver_id: "bob",
        delegation_chain: [],
        delegation_recorded?: true
      }

      for actor <- [ctx.writer, @machinery, nil] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Domain.record_approval_attempt(attempt, actor: actor)
      end
    end
  end
end
