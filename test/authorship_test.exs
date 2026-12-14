# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.AuthorshipTest do
  @moduledoc """
  A revision records who wrote it, and none of them puts it into force, when the host names an
  `AshCompliance.Authorship`.
  """

  use AshCompliance.DataCase, async: false

  require Ash.Query

  alias AshCompliance.Authorship
  alias AshCompliance.Authorship.Refused
  alias AshCompliance.Domain
  alias AshCompliance.Resources.RuleSetRevision
  alias AshCompliance.Test.RuleSets.{GlobalBaseline, TenantStrengthening}

  defmodule Who do
    @moduledoc false
    @behaviour AshCompliance.Authorship

    @impl true
    def who(%{machinery: true}), do: :system
    def who(%{answer: answer}), do: answer
    def who(%{acting_for: id}), do: {:automation, [id]}
    def who(%{id: id, operator: operator}), do: {:person, [id, operator]}
    def who(%{id: id}), do: {:person, [id]}
    def who(_nobody), do: :unknown
  end

  defmodule Scope do
    @moduledoc false
    @behaviour AshCompliance.WriteScope

    @impl true
    def organization(%{organization_id: id}), do: {:ok, id}
    def organization(_nobody), do: :none
  end

  @system %{machinery: true}

  setup do
    Application.put_env(:ash_compliance, :authorship, Who)

    on_exit(fn ->
      Application.delete_env(:ash_compliance, :authorship)
      Application.delete_env(:ash_compliance, :write_scope)
    end)

    org = Ecto.UUID.generate()
    %{org: org, ann: person("ann", org), ben: person("ben", org), cat: person("cat", org)}
  end

  defp person(id, org), do: %{id: id, organization_id: org}

  defp draft(org, actor, attrs, opts \\ []) do
    bundle = TenantStrengthening.__bundle__()

    %{
      organization_id: org,
      name: "rules-#{System.unique_integer([:positive])}",
      layer: :tenant_supplement,
      rules_json: AshRules.Ir.encode!(bundle),
      content_hash: bundle.content_hash
    }
    |> Map.merge(Map.new(attrs))
    |> Domain.draft_rule_set_revision([actor: actor, authorize?: false] ++ opts)
  end

  defp draft!(org, actor, attrs \\ %{}) do
    {:ok, revision} = draft(org, actor, attrs)
    revision
  end

  # Other rules, so that two drafts are not the same text.
  defp other_rules do
    bundle = GlobalBaseline.__bundle__()
    %{rules_json: AshRules.Ir.encode!(bundle), content_hash: bundle.content_hash}
  end

  defp approved!(revision) do
    revision
    |> Domain.validate_rule_set_revision!(authorize?: false)
    |> Domain.approve_rule_set_revision!(authorize?: false)
  end

  defp activate(revision, actor, opts \\ [authorize?: false]),
    do: Domain.activate_rule_set_revision(revision, [actor: actor] ++ opts)

  defp stored(revision), do: Ash.get!(RuleSetRevision, revision.id, authorize?: false)

  defp reason({:error, %{errors: errors}}) do
    [%Refused{reason: reason}] = Enum.filter(errors, &is_struct(&1, Refused))
    reason
  end

  describe "who may not put a revision into force" do
    test "its author, however the call is made", ctx do
      revision = ctx.org |> draft!(ctx.ann) |> approved!()

      for opts <- [[authorize?: false], [authorize?: true], []],
          write <- [&activate(revision, ctx.ann, &1), &activate(revision.id, ctx.ann, &1)] do
        assert reason(write.(opts)) == :author
      end

      future = %{effective_at: DateTime.add(DateTime.utc_now(), 3600)}

      assert reason(
               Domain.activate_rule_set_revision(revision, future,
                 actor: ctx.ann,
                 authorize?: false
               )
             ) == :author

      for actor <- [ctx.ann], strategy <- [:stream, [:atomic, :stream]] do
        assert %{status: :error} =
                 RuleSetRevision
                 |> Ash.Query.filter(id == ^revision.id)
                 |> Ash.bulk_update(:activate, %{},
                   actor: actor,
                   authorize?: false,
                   strategy: strategy,
                   return_errors?: true
                 )
      end

      assert stored(revision).status == :approved
    end

    test "nobody, with no actor named", ctx do
      revision = ctx.org |> draft!(ctx.ann) |> approved!()
      assert reason(activate(revision, nil)) == :not_a_person
      assert stored(revision).status == :approved
    end

    test "a program at work for somebody else, or an answer that names nobody", ctx do
      revision = ctx.org |> draft!(ctx.ann) |> approved!()

      for actor <- [
            %{acting_for: "ben"},
            %{answer: {:person, []}},
            %{answer: {:person, [nil]}},
            %{answer: {:person, [""]}},
            %{answer: {:person, "ben"}},
            %{answer: nil},
            %{answer: true}
          ],
          do: assert(reason(activate(revision, actor)) == :not_a_person)
    end

    test "an author acting as somebody else, and one that somebody else acts as", ctx do
      revision = ctx.org |> draft!(ctx.ann) |> approved!()

      for actor <- [%{id: "ben", operator: "ann"}, %{id: "ann", operator: "ben"}],
          do: assert(reason(activate(revision, actor)) == :author)

      assert {:ok, _active} = activate(revision, %{id: "ben", operator: "cat"})
    end

    test "a person, when its author is not on record", ctx do
      for actor <- [nil, %{answer: :unknown}] do
        revision = ctx.org |> draft!(actor) |> approved!()
        assert revision.author_ids == nil
        assert reason(activate(revision, ctx.ann)) == :author_unknown
      end
    end

    test "an author whose copy of the record says otherwise", ctx do
      revision = ctx.org |> draft!(ctx.ann) |> approved!()

      for author_ids <- [[], ["ben"], nil, %Ash.NotLoaded{}],
          do: assert(reason(activate(%{revision | author_ids: author_ids}, ctx.ann)) == :author)
    end

    test "the revision in force stays in force when the next one is refused", ctx do
      first = ctx.org |> draft!(@system, name: "rules") |> approved!()
      {:ok, first} = activate(first, ctx.ann)
      second = ctx.org |> draft!(ctx.ann, name: "rules", revision: "2") |> approved!()

      assert reason(activate(second, ctx.ann)) == :author
      assert stored(first).status == :active

      assert {:ok, _active} = activate(second, ctx.ben)
      assert stored(first).status == :retired
    end

    test "another organization's person is told that it is not there", ctx do
      Application.put_env(:ash_compliance, :write_scope, Scope)
      revision = ctx.org |> draft!(ctx.ann) |> approved!()
      elsewhere = person("ann", Ecto.UUID.generate())

      assert {:error, %{errors: [%Ash.Error.Query.NotFound{}]}} =
               activate(revision, elsewhere, authorize?: true)

      assert reason(activate(revision, ctx.ann, authorize?: true)) == :author
      assert {:ok, _active} = activate(revision, ctx.ben, authorize?: true)
    end
  end

  describe "who may" do
    test "a person who did not write it", ctx do
      revision = ctx.org |> draft!(ctx.ann) |> approved!()
      assert {:ok, %{status: :active, author_ids: ["ann"]}} = activate(revision, ctx.ben)
    end

    test "any person, when the system drafted it", ctx do
      revision = ctx.org |> draft!(@system) |> approved!()
      assert revision.author_ids == []
      assert {:ok, %{status: :active}} = activate(revision, ctx.ann)
    end

    test "the system, named as such", ctx do
      for author <- [ctx.ann, @system, nil] do
        revision = ctx.org |> draft!(author) |> approved!()
        assert {:ok, %{status: :active}} = activate(revision, @system)
      end
    end
  end

  describe "the authors" do
    test "are everybody behind the actor, and not the caller's to say", ctx do
      assert draft!(ctx.org, %{id: "ben", operator: "ann"}).author_ids == ["ben", "ann"]
      assert draft!(ctx.org, %{acting_for: "cat"}, other_rules()).author_ids == ["cat"]
      assert {:error, _not_an_input} = draft(ctx.org, ctx.ann, %{author_ids: ["ben"]})
    end

    test "of a colleague's draft that was changed are both", ctx do
      theirs = draft!(ctx.org, ctx.ann)
      mine = draft!(ctx.org, ctx.ben, Map.put(other_rules(), :based_on_id, theirs.id))
      assert mine.author_ids == ["ben", "ann"]
      mine = approved!(mine)

      for author <- [ctx.ann, ctx.ben], do: assert(reason(activate(mine, author)) == :author)

      again = draft!(ctx.org, ctx.cat, based_on_id: mine.id)
      assert again.author_ids == ["cat", "ben", "ann"]
      assert {:ok, _active} = activate(mine, ctx.cat)
    end

    test "of the same rules drafted by somebody else are both, also once the first is revoked",
         ctx do
      theirs = draft!(ctx.org, ctx.ann)
      assert draft!(ctx.org, ctx.ben).author_ids == ["ben", "ann"]

      Domain.revoke_rule_set_revision!(theirs, authorize?: false)
      assert draft!(ctx.org, ctx.ben).author_ids == ["ben", "ann"]
    end

    test "of the same rules are both when the hash the caller gives says otherwise", ctx do
      draft!(ctx.org, ctx.ann)
      assert draft!(ctx.org, ctx.ben, content_hash: "other").author_ids == ["ben", "ann"]

      "{" <> rest = AshRules.Ir.encode!(TenantStrengthening.__bundle__())
      spaced = "{ " <> rest
      attrs = %{content_hash: "another", rules_json: spaced}
      assert draft!(ctx.org, ctx.ben, attrs).author_ids == ["ben", "ann"]
    end

    test "of another organization's same rules are not told", ctx do
      draft!(Ecto.UUID.generate(), ctx.ann)
      draft!(nil, ctx.ann)
      assert draft!(ctx.org, ctx.ben).author_ids == ["ben"]
      assert draft!(nil, ctx.ben).author_ids == ["ben", "ann"]
    end

    test "of a revision that has been in force do not come along", ctx do
      first = ctx.org |> draft!(ctx.ann) |> approved!()
      {:ok, first} = activate(first, ctx.ben)
      assert draft!(ctx.org, ctx.cat, based_on_id: first.id).author_ids == ["cat"]

      Domain.retire_rule_set_revision!(first, authorize?: false)

      assert draft!(ctx.org, ctx.cat, based_on_id: first.id).author_ids ==
               ["cat", "cat"] |> Enum.uniq()
    end

    test "of a copy of a draft nobody is on record for is whoever copies it", ctx do
      unknown = draft!(ctx.org, nil)
      copy = ctx.org |> draft!(ctx.ann, based_on_id: unknown.id) |> approved!()

      assert copy.author_ids == ["ann"]
      assert reason(activate(copy, ctx.ann)) == :author
      assert {:ok, _active} = activate(copy, ctx.ben)
    end

    test "stay through the lifecycle, at every instant", ctx do
      {:ok, active} = ctx.org |> draft!(ctx.ann) |> approved!() |> activate(ctx.ben)
      assert stored(active).author_ids == ["ann"]
    end

    test "are not replaced by an upsert", ctx do
      revision = draft!(ctx.org, ctx.ann, name: "kept")

      assert {:error, error} =
               draft(ctx.org, ctx.ben, Map.put(other_rules(), :name, "kept"),
                 upsert?: true,
                 upsert_identity: :unique_revision
               )

      assert Exception.message(error) =~ "a revision is never changed"
      assert stored(revision).rules_json == revision.rules_json
      assert stored(revision).author_ids == ["ann"]
    end
  end

  describe "the revision one was made from" do
    test "is the organization's own or a shared one", ctx do
      theirs = draft!(Ecto.UUID.generate(), ctx.ann)
      shared = draft!(nil, ctx.ann, other_rules())

      assert draft!(ctx.org, ctx.ben, based_on_id: shared.id).author_ids == ["ben", "ann"]

      for id <- [theirs.id, Ecto.UUID.generate()] do
        assert {:error, %{errors: [%Ash.Error.Query.NotFound{}]}} =
                 draft(ctx.org, ctx.ben, based_on_id: id)
      end
    end
  end

  describe "with no setting" do
    setup do
      Application.delete_env(:ash_compliance, :authorship)
    end

    test "nothing is recorded and nobody is refused", ctx do
      for actor <- [ctx.ann, nil] do
        revision = ctx.org |> draft!(actor) |> approved!()
        assert revision.author_ids == nil
        assert Authorship.refusal(revision, actor) == nil
        assert {:ok, %{status: :active}} = activate(revision, actor)
      end
    end
  end

  test "the reason can be asked for before the act, and says nobody's name", ctx do
    revision = draft!(ctx.org, ctx.ann)

    assert Authorship.refusal(revision, ctx.ann) == :author
    assert Authorship.refusal(revision, ctx.ben) == nil
    assert Authorship.refusal(revision, @system) == nil
    assert Authorship.refusal(revision, nil) == :not_a_person
    assert Authorship.refusal(%{revision | author_ids: nil}, ctx.ben) == :author_unknown

    assert Authorship.refusal(
             Ash.Query.select(RuleSetRevision, [:id]) |> Ash.read_first!(authorize?: false),
             ctx.ben
           ) ==
             :author_unknown

    for reason <- [:author, :author_unknown, :not_a_person],
        do: refute(Exception.message(%Refused{reason: reason}) =~ "ann")
  end
end
