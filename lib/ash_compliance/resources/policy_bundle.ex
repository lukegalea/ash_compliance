# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Resources.PolicyBundle do
  @moduledoc """
  The immutable, content-hashed compiled artifact: the effective
  `AshRules.Ir.Bundle` for an organization at a point in time.

  `compile` resolves the catalog/profile/tenant layers through
  `AshCompliance.Compiler` (which fetches active rule set revisions, profile
  refinements and valid overrides for the organization), serializes the
  resulting bundle, and stores the JSON with its content hash and the
  compiler version. The create action re-runs the resolution *inside the
  action*, so the stored bundle always reflects the layer state at compile
  time — ad-hoc inheritance is refused by the compiler, not trusted to the
  caller.

  `activate` is validate-before-activate: the stored JSON is decoded through
  `AshRules.Ir.decode/1` (full verifiers) before the bundle may go live. A
  bundle that no longer decodes — corrupted, or produced by an incompatible
  compiler — cannot be activated.

  ## Bundles compiled under a declared scheme

  `compile` takes optional `scheme` (an `AshCompliance.Layering` module),
  `source` (an `AshCompliance.Compiler.ContributionSource` module) and
  `context` (the resolution context) arguments, passed straight to
  `AshCompliance.Compiler.compile/1`. Without them the compile is exactly the
  default one: the six-rank scheme over the database gather, and `scheme`
  stays `nil`. With a declared scheme the bundle records the scheme module's
  name in `scheme`, and its `contributions` are the source's lineage (or the
  resolution's per-rule steps, flattened, when the source declares none).

  The active and latest reads answer per scheme: with no `scheme` argument
  they read only default-scheme bundles, so a host that compiles a second
  slice under its own scheme never displaces the bundle its projector
  evaluates. Pass `scheme` (the module name, as stored) to read that slice's.
  """

  use AshCompliance.Resource, table: "policy_bundles"

  alias AshCompliance.Resources.PolicyBundle.CompileChange

  attributes do
    uuid_primary_key(:id)

    attribute(:organization_id, :uuid, allow_nil?: false, public?: true)
    attribute(:label, :string, public?: true)

    attribute(:rules_json, :string, allow_nil?: false, public?: true)
    attribute(:content_hash, :string, allow_nil?: false, public?: true)
    attribute(:manifest_revision, :string, allow_nil?: false, public?: true)
    attribute(:compiler_version, :string, allow_nil?: false, public?: true)

    attribute(:contributions, {:array, :map},
      default: [],
      public?: true,
      description: "The layers and revisions that contributed, as data (lineage)."
    )

    attribute(:status, :atom,
      constraints: [one_of: [:compiled, :active, :retired]],
      default: :compiled,
      allow_nil?: false,
      public?: true
    )

    attribute(:active_at, :utc_datetime_usec, public?: true)

    attribute(:scheme, :string,
      public?: true,
      description:
        "The AshCompliance.Layering module the bundle was compiled under; nil is the default six-rank scheme."
    )

    timestamps()
  end

  identities do
    identity(:unique_hash_per_org, [:organization_id, :content_hash])
  end

  actions do
    defaults([:read])

    create :compile do
      primary?(true)
      accept([:organization_id, :label])
      argument(:now, :utc_datetime_usec)

      argument(:scheme, :module,
        constraints: [behaviour: AshCompliance.Layering],
        description: "The layering scheme; absent, the default six-rank scheme."
      )

      argument(:source, :module,
        constraints: [behaviour: AshCompliance.Compiler.ContributionSource],
        description: "The contribution source; absent, the database gather."
      )

      argument(:context, :map, description: "The resolution context the source and scheme read.")

      change(CompileChange)
    end

    update :activate do
      accept([])
      require_atomic?(false)

      validate attribute_equals(:status, :compiled) do
        message("only a compiled bundle can be activated")
      end

      change({CompileChange, stage: :activate})
    end

    update :retire do
      accept([])
      require_atomic?(false)

      validate attribute_equals(:status, :active) do
        message("only an active bundle can be retired")
      end

      change(set_attribute(:status, :retired))
    end

    read :get_by_id do
      get_by([:id])
    end

    read :active_for_organization do
      argument(:organization_id, :uuid, allow_nil?: false)
      argument(:scheme, :string)
      get?(true)
      prepare(build(sort: [inserted_at: :desc], limit: 1))

      filter(
        expr(
          organization_id == ^arg(:organization_id) and status == :active and
            ((is_nil(^arg(:scheme)) and is_nil(scheme)) or scheme == ^arg(:scheme))
        )
      )
    end

    # The most recent bundle regardless of status: the editor's compile →
    # activate flow resumes from it after a reload, when the compiled bundle
    # is no longer in memory and the active read comes back nil.
    read :latest_for_organization do
      argument(:organization_id, :uuid, allow_nil?: false)
      argument(:scheme, :string)
      get?(true)
      prepare(build(sort: [inserted_at: :desc], limit: 1))

      filter(
        expr(
          organization_id == ^arg(:organization_id) and
            ((is_nil(^arg(:scheme)) and is_nil(scheme)) or scheme == ^arg(:scheme))
        )
      )
    end

    read :decoded do
      argument(:id, :uuid, allow_nil?: false)
      get_by([:id])
    end
  end

  calculations do
    calculate :decoded_bundle, :term do
      calculation({AshCompliance.Resources.PolicyBundle.DecodedBundle, []})
    end

    # What the rule sets the bundle was compiled from leave to their order
    # (`AshCompliance.Compiler.Warnings`). It reads those rule sets, so load it for a page
    # of bundles and not in a loop.
    calculate :warnings, {:array, :map} do
      public?(true)
      calculation({AshCompliance.Resources.PolicyBundle.Warnings, []})
    end
  end
end
