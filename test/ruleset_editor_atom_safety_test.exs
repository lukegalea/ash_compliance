# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.RulesetEditorAtomSafetyTest do
  @moduledoc """
  The ruleset editor never turns typed text into a new atom.

  Fact names, `one_of` values, atom-typed values and `$variable` names are
  typed by an operator, and the engine's IR holds them as atoms. The atom
  table is never collected, so an editor that made an atom from each typed
  name would let one session grow it without bound. The editor resolves each
  of them to an atom that already exists, or refuses the save with a
  diagnostic the operator sees.

  `async: false`: the atom-count assertions read a VM-wide counter, and a
  test running beside them could create atoms of its own.
  """

  use AshCompliance.WebConnCase, async: false

  alias AshCompliance.Resources.RuleSetRevision
  alias AshCompliance.Web.RulesetEditorLive.Impl
  alias AshCompliance.Web.TestOrg
  alias AshRules.Ir.Var

  @org TestOrg.organization_id()

  describe "known values" do
    test "round-trip through the bundle and back into the editor" do
      params = state_params()

      assert {:ok, bundle} = Impl.build_bundle(Impl.from_params(params))

      # The fact schema keeps its facts sorted by name.
      assert Enum.map(bundle.fact_schema.facts, & &1.name) == [:owner, :reviewed, :status]

      assert %{one_of: [:active, :suspended]} =
               Enum.find(bundle.fact_schema.facts, &(&1.name == :status))

      assert [rule] = bundle.rules

      assert [%{subject: %Var{name: :account}, name: :owner, value: :customer}] =
               rule.applicability

      assert [%{subject: %Var{name: :account}, name: :reviewed, value: true}] =
               rule.failure_conditions

      {:ok, decoded} = AshRules.Ir.decode(AshRules.Ir.encode!(bundle))
      editor = Impl.editor_from_bundle(revision_stub(), decoded)

      assert Impl.to_params(editor)["facts"] == Enum.sort_by(params["facts"], & &1["name"])
      assert Impl.to_params(editor)["rules"] == params["rules"]
    end
  end

  describe "unknown values" do
    test "an unknown fact name is refused with a diagnostic naming it" do
      name = random_name()
      params = put_in(state_params(), ["facts", Access.at(0), "name"], name)

      assert {:error, [message]} = Impl.build_bundle(Impl.from_params(params))
      assert message =~ name
    end

    test "an unknown one_of value is refused with a diagnostic naming it" do
      value = random_name()
      params = put_in(state_params(), ["facts", Access.at(0), "one_of"], "active, #{value}")

      assert {:error, [message]} = Impl.build_bundle(Impl.from_params(params))
      assert message =~ value
    end

    test "a predicate on a fact the rule set does not declare is refused" do
      name = random_name()

      params =
        put_in(state_params(), ["rules", Access.at(0), "requires", Access.at(0), "fact"], name)

      assert {:error, [message]} = Impl.build_bundle(Impl.from_params(params))
      assert message =~ name
      assert message =~ "not declared"
    end

    test "an unknown atom value is refused with a diagnostic naming it" do
      value = random_name()

      params =
        put_in(state_params(), ["rules", Access.at(0), "requires", Access.at(0), "value"], value)

      assert {:error, [message]} = Impl.build_bundle(Impl.from_params(params))
      assert message =~ value
    end

    test "an unknown variable name is refused, as a subject and as a value" do
      subject = random_name()
      value = random_name()

      params =
        state_params()
        |> put_in(["rules", Access.at(0), "requires", Access.at(0), "subject"], "$" <> subject)
        |> put_in(["rules", Access.at(0), "fails", Access.at(0), "value"], "$" <> value)

      assert {:error, messages} = Impl.build_bundle(Impl.from_params(params))
      assert Enum.any?(messages, &(&1 =~ "$" <> subject))
      assert Enum.any?(messages, &(&1 =~ "$" <> value))
    end

    test "the editor shows the refusal, stays up and stores nothing", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/editor")

      name = random_name()
      params = put_in(state_params(), ["facts", Access.at(0), "name"], name)

      view
      |> element("#draft-form")
      |> render_submit(%{"state" => Jason.encode!(params)})

      assert has_element?(view, "#ruleset-errors")
      assert render(view) =~ name
      assert drafts_for(@org) == []
    end
  end

  describe "the atom table" do
    test "building a bundle from random names creates no atoms" do
      # Warm up: the first refusal may load modules, and loading a module
      # adds its atoms.
      Enum.each(hostile_params(), &Impl.build_bundle(Impl.from_params(&1)))

      before = :erlang.system_info(:atom_count)

      for _round <- 1..50, params <- hostile_params() do
        assert {:error, _} = Impl.build_bundle(Impl.from_params(params))
      end

      assert :erlang.system_info(:atom_count) == before
    end

    test "submitting random names to the editor creates no atoms", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/editor")

      submit = fn params ->
        view
        |> element("#draft-form")
        |> render_submit(%{"state" => Jason.encode!(params)})
      end

      Enum.each(hostile_params(), submit)

      before = :erlang.system_info(:atom_count)

      for _round <- 1..10, params <- hostile_params(), do: submit.(params)

      assert :erlang.system_info(:atom_count) == before
      assert drafts_for(@org) == []
    end
  end

  # ── Fixtures ────────────────────────────────────────────────────────────────

  # Every typed name an operator can put in front of the IR, each set to a
  # name no atom has. Fresh names on every call.
  defp hostile_params do
    base = state_params()

    [
      put_in(base, ["facts", Access.at(0), "name"], random_name()),
      put_in(base, ["facts", Access.at(0), "one_of"], "#{random_name()}, #{random_name()}"),
      put_in(base, ["rules", Access.at(0), "requires", Access.at(0), "fact"], random_name()),
      put_in(base, ["rules", Access.at(0), "requires", Access.at(0), "value"], random_name()),
      put_in(
        base,
        ["rules", Access.at(0), "requires", Access.at(0), "subject"],
        "$" <> random_name()
      ),
      put_in(base, ["rules", Access.at(0), "fails", Access.at(0), "value"], "$" <> random_name())
    ]
  end

  defp random_name do
    "zq_" <> Base.encode32(:crypto.strong_rand_bytes(10), case: :lower, padding: false)
  end

  # Every name in here is an atom the test fixtures' DSL rule sets already
  # declare.
  defp state_params do
    %{
      "revision_id" => nil,
      "status" => "new",
      "name" => "atom-safety-" <> AshCompliance.Support.unique(),
      "revision" => "1",
      "layer" => "global_mandatory",
      "combining" => "deny_overrides",
      "source_module" => "",
      "facts" => [
        %{
          "name" => "status",
          "type" => "atom",
          "one_of" => "active, suspended",
          "missing" => "false",
          "description" => ""
        },
        %{
          "name" => "reviewed",
          "type" => "boolean",
          "one_of" => "",
          "missing" => "no_fact",
          "description" => ""
        },
        %{
          "name" => "owner",
          "type" => "atom",
          "one_of" => "",
          "missing" => "false",
          "description" => ""
        }
      ],
      "rules" => [
        %{
          "name" => "owned accounts carry a recorded review",
          "id" => "kyc.owned_reviewed",
          "severity" => "high",
          "outcome" => "noncompliant",
          "gap" => "kyc.review",
          "message" => "",
          "requires" => [%{"subject" => "$account", "fact" => "owner", "value" => "customer"}],
          "fails" => [%{"subject" => "$account", "fact" => "reviewed", "value" => "true"}]
        }
      ]
    }
  end

  defp revision_stub do
    %{
      id: nil,
      status: :new,
      name: "",
      revision: "1",
      layer: :global_mandatory,
      combining: :deny_overrides,
      source_module: nil
    }
  end

  defp drafts_for(organization_id) do
    RuleSetRevision
    |> Ash.Query.for_read(:read, %{}, authorize?: false)
    |> Ash.Query.do_filter(organization_id: organization_id, status: :draft)
    |> Ash.read!(authorize?: false)
  end
end
