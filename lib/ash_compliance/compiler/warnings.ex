# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Compiler.Warnings do
  @moduledoc """
  What the active rule sets of a compile leave to their order, and nobody chose.

  The compile takes what they say and makes one bundle. Where they say two things about one
  rule, the order of the rule sets chooses (`AshCompliance.Compiler.DatabaseSource`, "The
  order"): that is the same every time, but it is a choice nobody made. A warning names it:

    * `:rule_declared_differently`: two or more active rule sets of one layer declare one
      rule id, and not all alike. Rule sets that declare
      it alike give no warning, and neither does a set of a stricter layer that replaces it:
      that is what layers are for.
    * `:several_active_revisions`: more than one revision of one rule set is active.
      Activation succeeds the revision in force, so this is a pair made before it did so
      for a set every organization shares. Their rules give no `:rule_declared_differently`
      warning of their own.

  `AshCompliance.Compiler.compile/1` refuses a compile that has one, with `refusal/1` for
  each: two sets that disagree about a rule are refused as two that disagree about a fact
  are. `AshCompliance.Compiler.warnings/1` still lists them, so a page can say what to put
  right, and a bundle compiled before the refusal keeps its own.

  Each one also has a `:term` and a `:value`, which hold no words of their own, for a page
  that lists the warnings as labeled values in any language: the rule id (or the name of the
  rule set), and the rule sets it concerns as `name revision`, in the compile's order, so
  the first one is the one that applies.

  `AshCompliance.Compiler.warnings/1` lists them for what would be compiled now (or with a
  candidate, for a trial), and `AshCompliance.Compiler.bundle_warnings/1` for the rule sets a
  stored bundle was compiled from.
  """

  alias AshCompliance.Compiler.Layer

  @typedoc "A rule set revision, as a warning names it."
  @type rule_set :: %{
          id: term(),
          name: String.t(),
          revision: String.t(),
          organization_id: term() | nil
        }

  @type t ::
          %{
            kind: :rule_declared_differently,
            layer: atom(),
            rule_id: String.t(),
            rule_sets: [rule_set(), ...],
            applies: rule_set(),
            message: String.t(),
            term: String.t(),
            value: String.t()
          }
          | %{
              kind: :several_active_revisions,
              layer: atom(),
              name: String.t(),
              organization_id: term() | nil,
              rule_sets: [rule_set(), ...],
              applies: rule_set(),
              message: String.t(),
              term: String.t(),
              value: String.t()
            }

  @doc """
  The warnings of `decoded`: the active rule set revisions of one compile, each with its
  decoded `AshRules.Ir.Bundle`, as `{revision, bundle}`. They are taken in the compile's
  order, whatever order they are given in.
  """
  @spec find([{map(), AshRules.Ir.Bundle.t()}]) :: [t()]
  def find(decoded) do
    decoded = Enum.sort_by(decoded, fn {revision, _bundle} -> order(revision) end)
    several_revisions(decoded) ++ declared_differently(decoded)
  end

  @doc "Why a compile with `warning` is refused, naming the rule and the rule sets."
  @spec refusal(t()) :: String.t()
  def refusal(%{kind: :rule_declared_differently} = warning) do
    "the rule sets #{names(warning.rule_sets)} of the layer #{warning.layer} declare the rule " <>
      "#{inspect(warning.rule_id)} differently: declare it alike in each, or in one of them only"
  end

  def refusal(%{kind: :several_active_revisions} = warning) do
    "#{length(warning.rule_sets)} revisions of the rule set #{inspect(warning.name)} are active " <>
      "(#{Enum.map_join(warning.rule_sets, ", ", &inspect(&1.revision))}): retire all but one"
  end

  @doc "The order of the compile: by layer, outermost first; shared sets first; then by name, revision and id."
  @spec order(map()) :: tuple()
  def order(revision) do
    {Layer.rank(revision.layer), revision.organization_id != nil, revision.name,
     revision.revision, revision.id}
  end

  defp several_revisions(decoded) do
    decoded
    |> Enum.map(&elem(&1, 0))
    |> Enum.group_by(&set_key/1)
    |> Enum.filter(fn {_key, revisions} -> length(revisions) > 1 end)
    |> Enum.sort_by(fn {_key, [first | _]} -> order(first) end)
    |> Enum.map(fn {_key, [first | _] = revisions} ->
      sets = Enum.map(revisions, &rule_set/1)

      %{
        kind: :several_active_revisions,
        layer: first.layer,
        name: first.name,
        organization_id: first.organization_id,
        rule_sets: sets,
        applies: hd(sets),
        term: first.name,
        value: listed(sets),
        message:
          "#{length(sets)} revisions of the rule set #{inspect(first.name)} are active " <>
            "(#{Enum.map_join(sets, ", ", &inspect(&1.revision))}); where they declare a rule " <>
            "differently, revision #{inspect(hd(sets).revision)} applies"
      }
    end)
  end

  defp declared_differently(decoded) do
    decoded
    |> Enum.flat_map(fn {revision, bundle} ->
      Enum.map(bundle.rules, &{{revision.layer, &1.id}, revision, &1})
    end)
    |> Enum.group_by(&elem(&1, 0), fn {_key, revision, rule} -> {revision, rule} end)
    |> Enum.filter(fn {_key, declarations} -> differ?(declarations) end)
    |> Enum.sort_by(fn {{_layer, rule_id}, [{first, _rule} | _]} -> {order(first), rule_id} end)
    |> Enum.map(fn {{layer, rule_id}, declarations} ->
      sets = Enum.map(declarations, fn {revision, _rule} -> rule_set(revision) end)
      applies = hd(sets)

      %{
        kind: :rule_declared_differently,
        layer: layer,
        rule_id: rule_id,
        rule_sets: sets,
        applies: applies,
        term: rule_id,
        value: listed(sets),
        message:
          "the rule sets #{names(sets)} of the layer #{layer} declare the rule " <>
            "#{inspect(rule_id)} differently; the declaration of #{inspect(applies.name)} applies"
      }
    end)
  end

  # Declarations differ when they are not all alike, and come from more than one rule set: the
  # revisions of one set have their own warning.
  defp differ?(declarations) do
    sets = declarations |> Enum.map(fn {revision, _rule} -> set_key(revision) end) |> Enum.uniq()
    rules = declarations |> Enum.map(fn {_revision, rule} -> rule end) |> Enum.uniq()
    length(sets) > 1 and length(rules) > 1
  end

  defp set_key(revision), do: {revision.organization_id, revision.name}

  defp rule_set(revision) do
    %{
      id: revision.id,
      name: revision.name,
      revision: revision.revision,
      organization_id: revision.organization_id
    }
  end

  defp listed(sets), do: Enum.map_join(sets, ", ", &"#{&1.name} #{&1.revision}")

  defp names(sets) do
    names = sets |> Enum.map(& &1.name) |> Enum.uniq() |> Enum.map(&inspect/1)
    {init, [last]} = Enum.split(names, -1)
    if init == [], do: last, else: Enum.join(init, ", ") <> " and " <> last
  end
end
