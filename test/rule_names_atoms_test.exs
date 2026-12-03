# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.RuleNamesAtomsTest do
  @moduledoc """
  Rule names are strings end to end: deriving facts from an event, evaluating
  a record's status and asking its questions over bundles whose fact names,
  `one_of` values, variables and `:atom` values were never atoms creates no
  atoms.

  `async: false`: the assertions read the VM-wide atom count.
  """

  use AshCompliance.DataCase, async: false

  alias AshCompliance.Projector
  alias AshCompliance.Status

  @control "fresh.control"
  @org Ecto.UUID.generate()

  test "results spell names as strings" do
    [name] = fresh_names(1)
    bundle = bundle(name)

    assert {:ok, [{"s", ^name, ^name}, {"s", "tag", "other"}]} =
             Projector.Facts.from_metadata(event(name), bundle)

    assert {:ok, status} =
             Status.for(:record,
               organization: @org,
               bundle: bundle,
               facts: [{"s", "tag", "other"}]
             )

    assert status.status == :unknown
    assert [{"s", ^name, ^name}] = status.missing_facts

    assert {:ok, [%{"predicate" => ^name, "subject" => "s"}]} =
             Status.questions(status, bundle)
  end

  test "deriving facts, evaluating and asking with 100 fresh names create no atoms" do
    # Once to load every module the path passes through: loading a module adds
    # its own atoms, which is not what this measures.
    exercise(fresh_names(1))

    # The atom count is VM-wide, and another process (the test formatter, the
    # logger) can load a module mid-measurement. A path that made atoms would
    # add at least one per name on every attempt, so one clean attempt out of
    # three is proof.
    attempts =
      for _attempt <- 1..3 do
        names = fresh_names(100)
        before = :erlang.system_info(:atom_count)
        exercise(names)
        delta = :erlang.system_info(:atom_count) - before

        for name <- names do
          assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
        end

        delta
      end

    assert 0 in attempts, "atom count grew on every attempt: #{inspect(attempts)}"
  end

  defp exercise(names) do
    for name <- names do
      bundle = bundle(name)

      assert {:ok, ops} = Projector.translate(event(name), finding_row(), bundle, [])
      assert {:set, :status, :noncompliant} in ops
      assert {:ok, facts} = Projector.Facts.from_metadata(event(name), bundle)

      assert {:ok, %Status{status: :noncompliant}} =
               Status.for(:record, organization: @org, bundle: bundle, facts: facts)

      assert {:ok, status} =
               Status.for(:record,
                 organization: @org,
                 bundle: bundle,
                 facts: [{"s", "tag", "other"}]
               )

      assert {:ok, [_question]} = Status.questions(status, bundle)
    end
  end

  # One bundle per name, whose fact name, `one_of` value, variable name and
  # `:atom` literal are all that name.
  defp bundle(name) do
    json = %{
      "fact_schema" => [
        %{
          "name" => name,
          "type" => "atom",
          "one_of" => [name],
          "missing" => "unknown",
          "description" => "Is it #{name}?"
        },
        %{"name" => "tag", "type" => "atom"}
      ],
      "rules" => [
        %{
          "id" => "fresh",
          "name" => "fresh",
          "severity" => "low",
          "applicability" => [
            %{"op" => "has", "subject" => %{"var" => name}, "name" => "tag", "value" => "other"},
            %{"op" => "has", "subject" => %{"var" => name}, "name" => name, "value" => name}
          ],
          "failure_conditions" => [
            %{"op" => "neg", "subject" => %{"var" => name}, "name" => "tag", "value" => name}
          ],
          "outcome" => %{"outcome" => "noncompliant", "gap" => @control}
        }
      ]
    }

    AshRules.Ir.decode!(Jason.encode!(json))
  end

  defp event(name) do
    AshCompliance.Testing.event(
      action: :fresh,
      occurred_at: ~U[2026-12-03 12:00:00Z],
      metadata: %{
        "organization_id" => @org,
        "control_id" => @control,
        "subject_type" => "thing",
        "subject_id" => "s",
        "facts" => [["s", name, name], ["s", "tag", "other"]]
      }
    )
  end

  defp finding_row do
    %AshCompliance.Resources.Finding{
      organization_id: @org,
      control_id: @control,
      subject_type: "thing",
      subject_id: "s",
      status: :unknown,
      breach_count: 0
    }
  end

  defp fresh_names(count),
    do: for(_ <- 1..count, do: "fresh_#{System.unique_integer([:positive])}")
end
