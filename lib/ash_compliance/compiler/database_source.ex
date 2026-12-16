# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Compiler.DatabaseSource do
  @moduledoc """
  The default `AshCompliance.Compiler.ContributionSource`: active
  `RuleSetRevision` rows (as `:add` at their layer), in-force
  `PolicyOverride` rows (`:waive` / `:replace` at `:approved_override`), and
  the tenant policy set's `ProfileRevision` operations (`:exclude`,
  `:refine`, `:parameterize` at `:profile_refinement`; `include` and
  `supplement` are documentary and contribute nothing).

  Every contribution is unscoped: this source compiles organization-wide
  bundles. Its lineage and manifest revision are the revision-level forms the
  `PolicyBundle` has always stored.

  Options: `:organization_id` (required), `:now` (the compile clock,
  defaulting to now truncated to seconds) and `:candidate`.

  `:candidate` is a `RuleSetRevision` that need not be active. The gather is
  then the one that would hold if it were: it takes the place of the active
  revision of its organization and name, as `activate` would have it, whatever
  its status. Nothing is written. This is how a draft is compiled for a trial
  (`AshCompliance.RuleSet.Trial`); a bundle that goes into force is compiled
  without it, from what is active.

  ## The order

  The same rules always get the same hash, so nothing here follows the order the
  database returns rows in.

    * Rule sets are in the order of their layer, outermost first; in one layer the
      ones every organization shares come first, then by name, revision and id. The
      candidate has the place it would have in force. Where two sets of one layer
      declare the same rule alike, the first one's stands; when they declare it
      differently the compile is refused (`AshCompliance.Compiler.Warnings`).
    * Overrides are in the order they were approved, then by id. Of two
      replacements of one rule, the later stands.
    * Profile revisions and their operations keep the order they are stored in,
      which a person gave them: of two refinements of one rule, the later stands.

  ## A fact that several rule sets declare

  The declarations must agree on type, `one_of`, absence and cardinality, or the
  compile is refused. They are then one declaration: sensitive, and tenant-scoped,
  when any of them says so; with the dependencies of all of them; and with the
  first description and the first source that one of them gives, in the order of
  the rule sets.
  """

  @behaviour AshCompliance.Compiler.ContributionSource

  alias AshCompliance.Compiler.Warnings
  alias AshCompliance.Domain
  alias AshRules.Ir

  @override_layer :approved_override
  @profile_layer :profile_refinement

  @impl true
  def gather(opts) do
    organization_id = Keyword.fetch!(opts, :organization_id)
    now = Keyword.get(opts, :now) || DateTime.utc_now() |> DateTime.truncate(:second)

    with {:ok, rule_sets} <-
           organization_id
           |> active_rule_sets(now)
           |> with_candidate(opts[:candidate], organization_id),
         inputs = %{
           organization_id: organization_id,
           now: now,
           rule_sets: Enum.sort_by(rule_sets, &rule_set_order/1),
           profile_revisions: profile_revisions(organization_id),
           overrides: valid_overrides(organization_id, now)
         },
         {:ok, decoded, adds, schema} <- decode_sources(inputs) do
      {:ok,
       %{
         contributions:
           adds ++ override_contributions(inputs.overrides) ++ profile_contributions(inputs),
         fact_schema: schema,
         context: %{},
         inputs: inputs,
         warnings: Warnings.find(decoded)
       }}
    end
  end

  # --- gathering ---------------------------------------------------------------

  # Sorted here and not in the read, so that no database collation is in the order.
  defp rule_set_order(revision), do: Warnings.order(revision)

  defp override_order(override),
    do: {DateTime.to_unix(override.approved_at, :microsecond), override.id}

  # Trusted machinery: the compile is a headless system operation (the
  # PolicyBundle compile action, a host console, a worker) — no user request
  # is attached, so these reads run under `authorize?: false` on purpose.
  # Host-facing entry points thread `actor:`/`authorize?:` instead (see
  # `AshCompliance.Oscal` and `AshCompliance.Testing`).
  defp active_rule_sets(organization_id, now) do
    # The compile clock IS the as-of (§1): the same pinned `now` that drives
    # waiver expiry drives the revision reads, so one instant governs the
    # whole gather and the compile stays deterministic — "in force at now"
    # is the temporal containment read, not a wall-clock glance. Plain reads
    # are as-of-now, so an unpinned compile behaves exactly as before the
    # swap.
    Domain.active_rule_set_revisions!(organization_id, as_of: now, authorize?: false)
  end

  defp with_candidate(active, nil, _organization_id), do: {:ok, active}

  defp with_candidate(_active, %{scheme: scheme}, _organization_id) when not is_nil(scheme),
    do: {:error, "the candidate belongs to the layering scheme #{scheme}, not to this compile"}

  defp with_candidate(active, %{organization_id: owner} = candidate, organization_id)
       when owner in [nil, organization_id] do
    others =
      Enum.reject(active, fn revision ->
        revision.id == candidate.id or
          (revision.organization_id == owner and revision.name == candidate.name)
      end)

    {:ok, others ++ [candidate]}
  end

  defp with_candidate(_active, _candidate, _organization_id),
    do: {:error, "the candidate belongs to another organization"}

  defp profile_revisions(organization_id) do
    # Absence is meaningful: no tenant policy set yet means no tailoring, so
    # the action carries not_found_error?: false and yields {:ok, nil}.
    {:ok, policy_set} = Domain.tenant_policy_set(organization_id, authorize?: false)

    case policy_set do
      nil ->
        []

      policy_set ->
        Enum.map(policy_set.profile_revision_ids, fn id ->
          Domain.get_profile_revision_by_id!(id, authorize?: false)
        end)
    end
  end

  defp valid_overrides(organization_id, now) do
    organization_id
    |> Domain.valid_policy_overrides!(now, authorize?: false)
    |> Enum.sort_by(&override_order/1)
  end

  # --- decoding ------------------------------------------------------------------

  # Every active rule set revision contributes its rules at its layer. The
  # fact schemas of all sources are merged; duplicate predicates must agree
  # on type and semantics or the compile is refused.
  defp decode_sources(inputs) do
    decoded =
      Enum.map(inputs.rule_sets, fn revision ->
        case Ir.decode(revision.rules_json) do
          {:ok, bundle} -> {:ok, {revision, bundle}}
          {:error, errors} -> {:error, revision.name, errors}
        end
      end)

    errors =
      for {:error, name, errors} <- decoded,
          error <- List.wrap(errors) do
        "rule set #{inspect(name)} does not decode: #{error}"
      end

    if errors != [] do
      {:error, errors}
    else
      contributions =
        Enum.flat_map(decoded, fn {:ok, {revision, bundle}} ->
          Enum.map(bundle.rules, fn rule ->
            %{
              op: :add,
              rule_id: rule.id,
              rule: rule,
              layer: revision.layer,
              combining: revision.combining,
              source_id: revision.id,
              source: revision.name
            }
          end)
        end)

      decoded = Enum.map(decoded, fn {:ok, pair} -> pair end)
      bundles = Enum.map(decoded, fn {_, bundle} -> bundle end)

      with {:ok, schema} <- merge_fact_schemas(bundles) do
        {:ok, decoded, contributions, schema}
      end
    end
  end

  defp merge_fact_schemas(bundles) do
    facts =
      bundles
      |> Enum.flat_map(& &1.fact_schema.facts)
      |> Enum.group_by(& &1.name)
      |> Enum.map(fn {_name, same_name} ->
        same_name
        |> Enum.uniq_by(&{&1.type, &1.one_of, &1.missing, &1.cardinality})
        |> case do
          [_agreed] -> merge_declarations(same_name)
          _conflicting -> :conflict
        end
      end)

    if Enum.any?(facts, &(&1 == :conflict)) do
      {:error,
       "contributing rule sets declare the same fact with conflicting types or absence semantics"}
    else
      {:ok, AshRules.Ir.FactSchema.new(facts)}
    end
  end

  # One declaration stays as it was written. Dependencies are a set, so those of
  # declarations that differ are sorted.
  defp merge_declarations([first | _] = declarations) do
    %{
      first
      | description: Enum.find_value(declarations, & &1.description),
        source: Enum.find_value(declarations, & &1.source),
        dependencies: declarations |> Enum.map(& &1.dependencies) |> Enum.uniq() |> union(),
        sensitive?: Enum.any?(declarations, & &1.sensitive?),
        tenant_scoped?: Enum.any?(declarations, & &1.tenant_scoped?)
    }
  end

  defp union([dependencies]), do: dependencies
  defp union(lists), do: lists |> Enum.concat() |> Enum.uniq() |> Enum.sort()

  # Overrides are approval artifacts at the override layer. A `:waive` is an
  # exclusion; anything else is a replacement whose rule set is decoded here
  # (a decode failure is carried, and refused only if the replacement passes
  # its permission checks first — the order the compiler always checked in).
  defp override_contributions(overrides) do
    Enum.map(overrides, fn override ->
      base = %{
        rule_id: override.rule_id,
        layer: @override_layer,
        combining: :deny_overrides,
        source_id: override.id,
        source: "override:#{override.id}"
      }

      case override.kind do
        :waive -> Map.put(base, :op, :waive)
        _replace -> Map.merge(base, %{op: :replace, rules: replacement_rules(override)})
      end
    end)
  end

  defp replacement_rules(%{replacement_rules_json: json}) when json in [nil, ""], do: nil

  defp replacement_rules(%{replacement_rules_json: json}) do
    case Ir.decode(json) do
      {:ok, bundle} -> bundle.rules
      {:error, errors} -> {:error, List.wrap(errors)}
    end
  end

  defp profile_contributions(inputs) do
    Enum.flat_map(inputs.profile_revisions, fn revision ->
      revision.operations
      # Operations round-trip through JSONB storage (string keys/values);
      # normalize back to the atom-keyed form before use.
      |> Enum.map(fn operation ->
        {:ok, normalized} = AshCompliance.Oscal.ProfileOperation.normalize(operation)
        normalized
      end)
      |> Enum.reject(&(&1.op in [:include, :supplement]))
      |> Enum.map(fn operation ->
        %{
          op: operation.op,
          rule_id: operation.target,
          layer: @profile_layer,
          severity: operation[:severity],
          message: operation[:message],
          params: operation[:params] || %{},
          source_id: revision.id,
          source: "profile:#{revision.id}"
        }
      end)
    end)
  end

  # --- lineage and manifest ------------------------------------------------------

  @impl true
  def lineage(%{inputs: inputs}, resolution) do
    exclusions =
      resolution.excluded |> Enum.map(& &1.rule_id) |> Enum.reverse() |> Enum.uniq()

    winners = resolution.winners
    all = resolution.declarations ++ resolution.replacements

    revision_lineage =
      Enum.map(inputs.rule_sets, fn revision ->
        included =
          Enum.count(winners, fn contribution ->
            contribution.source_id == revision.id and contribution.layer == revision.layer
          end)

        waived =
          revision.rules_json
          |> Ir.decode()
          |> case do
            {:ok, bundle} ->
              Enum.count(bundle.rules, &(&1.id in exclusions))

            {:error, _} ->
              0
          end

        effect =
          cond do
            included > 0 -> :included
            waived > 0 -> :excluded_by_waiver
            true -> :included
          end

        %{
          layer: revision.layer,
          source: revision.name,
          revision_id: revision.id,
          effect: effect,
          rule_count: included
        }
      end)

    override_lineage =
      resolution.replacements
      |> Enum.group_by(& &1.source_id)
      |> Enum.map(fn {_source_id, group} ->
        %{
          layer: hd(group).layer,
          source: hd(group).source,
          revision_id: hd(group).source_id,
          effect: :replaced,
          rule_count: length(group)
        }
      end)

    waiver_lineage =
      Enum.map(exclusions, fn rule_id ->
        contributing = Enum.find(all, &(&1.rule_id == rule_id))

        %{
          layer: @override_layer,
          source: "waiver of #{rule_id}",
          revision_id: contributing && contributing.source_id,
          effect: :excluded_by_waiver,
          rule_count: 1
        }
      end)

    revision_lineage ++ override_lineage ++ waiver_lineage
  end

  @impl true
  def revision(%{inputs: inputs} = gathered, resolution) do
    lineage = lineage(gathered, resolution)
    rule_set_ids = inputs.rule_sets |> Enum.map(& &1.id) |> Enum.sort()
    profile_ids = inputs.profile_revisions |> Enum.map(& &1.id) |> Enum.sort()
    override_ids = Enum.map(inputs.overrides, & &1.id) |> Enum.sort()

    [
      "org:#{inputs.organization_id}",
      "rs:#{Enum.join(rule_set_ids, ",")}",
      "pr:#{Enum.join(profile_ids, ",")}",
      "ov:#{Enum.join(override_ids, ",")}",
      "effects:#{Enum.map_join(lineage, "|", &"#{&1.layer}:#{&1.effect}:#{&1.rule_count}")}"
    ]
    |> Enum.join(";")
  end
end
