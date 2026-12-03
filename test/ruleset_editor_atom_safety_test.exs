# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.RulesetEditorAtomSafetyTest do
  @moduledoc """
  The ruleset editor never turns typed text into a new atom.

  Fact names, `one_of` values, `:atom`-typed values and `$variable` names are
  typed by an operator. The rule IR holds them as strings, so the editor puts
  them into the bundle as typed and the atom table, which is never collected,
  does not grow with what a session types. The one check on a name is that a
  predicate names a fact the rule set declares.

  `async: false`: the atom-count assertions read a VM-wide counter, and a
  test running beside them could create atoms of its own.
  """

  use AshCompliance.WebConnCase, async: false

  alias AshCompliance.Resources.RuleSetRevision
  alias AshCompliance.Web.RulesetEditorLive.Impl
  alias AshCompliance.Web.TestOrg
  alias AshRules.Ir.Var

  @org TestOrg.organization_id()

  describe "names are strings" do
    test "round-trip through the bundle and back into the editor" do
      params = state_params()

      assert {:ok, bundle} = Impl.build_bundle(Impl.from_params(params))

      # The fact schema keeps its facts sorted by name.
      assert Enum.map(bundle.fact_schema.facts, & &1.name) == ["owner", "reviewed", "status"]

      assert %{one_of: ["active", "suspended"]} =
               Enum.find(bundle.fact_schema.facts, &(&1.name == "status"))

      assert [rule] = bundle.rules

      assert [%{subject: %Var{name: "account"}, name: "owner", value: "customer"}] =
               rule.applicability

      assert [%{subject: %Var{name: "account"}, name: "reviewed", value: true}] =
               rule.failure_conditions

      {:ok, decoded} = AshRules.Ir.decode(AshRules.Ir.encode!(bundle))
      editor = Impl.editor_from_bundle(revision_stub(), decoded)

      assert Impl.to_params(editor)["facts"] == Enum.sort_by(params["facts"], & &1["name"])
      assert Impl.to_params(editor)["rules"] == params["rules"]
    end

    test "a new fact name, one_of value, atom value and variable go in as typed" do
      [fact, one_of, value, variable] = for _ <- 1..4, do: random_name()

      params =
        state_params()
        |> put_in(["facts", Access.at(2), "name"], fact)
        |> put_in(["facts", Access.at(0), "one_of"], "active, #{one_of}")
        |> put_in(["rules", Access.at(0), "requires", Access.at(0), "fact"], fact)
        |> put_in(["rules", Access.at(0), "requires", Access.at(0), "value"], value)
        |> put_in(["rules", Access.at(0), "requires", Access.at(0), "subject"], "$" <> variable)
        |> put_in(["rules", Access.at(0), "fails", Access.at(0), "subject"], "$" <> variable)

      assert {:ok, bundle} = Impl.build_bundle(Impl.from_params(params))

      assert %{type: :atom} = Enum.find(bundle.fact_schema.facts, &(&1.name == fact))

      assert %{one_of: ["active", ^one_of]} =
               Enum.find(bundle.fact_schema.facts, &(&1.name == "status"))

      assert [%{subject: %Var{name: ^variable}, name: ^fact, value: ^value}] =
               hd(bundle.rules).applicability

      for name <- [fact, one_of, value, variable] do
        assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
      end
    end

    test "a predicate on a fact the rule set does not declare is refused" do
      name = random_name()

      params =
        put_in(state_params(), ["rules", Access.at(0), "requires", Access.at(0), "fact"], name)

      assert {:error, [message]} = Impl.build_bundle(Impl.from_params(params))
      assert message =~ name
      assert message =~ "not declared"
    end

    test "the editor shows the refusal, stays up and stores nothing", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/editor")

      name = random_name()

      params =
        put_in(state_params(), ["rules", Access.at(0), "requires", Access.at(0), "fact"], name)

      view
      |> element("#draft-form")
      |> render_submit(%{"state" => Jason.encode!(params)})

      assert has_element?(view, "#ruleset-errors")
      assert render(view) =~ name
      assert drafts_for(@org) == []
    end
  end

  describe "the atom table" do
    test "building bundles from 100 fresh names creates no atoms" do
      # Once to load every module the path passes through: loading a module
      # adds its own atoms, which is not what this measures.
      Enum.each(hostile_params(), &Impl.build_bundle(Impl.from_params(&1)))

      # The atom count is VM-wide, and another process (the test formatter, the
      # logger) can load a module mid-measurement. An editor that made atoms
      # would add one per name on every attempt, so one clean attempt out of
      # three is proof.
      attempts =
        for _attempt <- 1..3 do
          params = for _round <- 1..17, params <- hostile_params(), do: params
          before = :erlang.system_info(:atom_count)
          Enum.each(params, &Impl.build_bundle(Impl.from_params(&1)))
          :erlang.system_info(:atom_count) - before
        end

      assert 0 in attempts, "atom count grew on every attempt: #{inspect(attempts)}"
    end

    test "submitting fresh names to the editor creates no atoms", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/editor")

      submit = fn params ->
        view
        |> element("#draft-form")
        |> render_submit(%{"state" => Jason.encode!(params)})
      end

      Enum.each(hostile_params(), submit)

      attempts =
        for _attempt <- 1..3 do
          params = for _round <- 1..5, params <- hostile_params(), do: params
          before = :erlang.system_info(:atom_count)
          Enum.each(params, submit)
          :erlang.system_info(:atom_count) - before
        end

      assert 0 in attempts, "atom count grew on every attempt: #{inspect(attempts)}"
    end
  end

  # ── Fixtures ────────────────────────────────────────────────────────────────

  # Every typed name an operator can put in front of the IR, each set to a
  # name no atom has (one of them a predicate on an undeclared fact, which is
  # refused). Fresh names on every call.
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
