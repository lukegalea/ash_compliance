# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Compiler.ContributionSource do
  @moduledoc """
  Where `AshCompliance.Compiler.compile/1` gets its contributions.

  Gathering is split from merging: a source reads whatever it reads (rows,
  files, another bounded context) and returns contributions in the shape
  `AshCompliance.Compiler.resolve/3` documents, plus the fact schema the
  verifier checks the effective rules against. The compiler then resolves
  them through the scheme it was given. A source never decides precedence.

  The order of `:contributions` means something: between two of one layer that
  declare or edit the same rule, the scheme goes by it. A source that reads rows
  puts them in an order of its own, and never in the one the database returns.

  `AshCompliance.Compiler.DatabaseSource` is the default: today's
  `RuleSetRevision` / `ProfileRevision` / `PolicyOverride` gather.

  Callbacks:

    * `c:gather/1` — required. Receives the compile options (so a host source
      can take its own, e.g. `:job_id`). Returns `{:ok, gathered}` where
      `gathered` has `:contributions` and `:fact_schema` and may have
      `:context` (used when the caller passes none), `:warnings` (what
      `AshCompliance.Compiler.warnings/1` lists; the default source's are
      `AshCompliance.Compiler.Warnings`) and anything else the source's other
      callbacks need.
    * `c:revision/2` — optional. The manifest revision string stored on the
      bundle. Defaults to a digest of the scheme, context and contributing
      source ids.
    * `c:lineage/2` — optional. The lineage `compile/1` returns. Defaults to
      the resolution's per-rule lineage map.
  """

  alias AshCompliance.Compiler.Resolution

  @type gathered() :: %{
          required(:contributions) => [map()],
          required(:fact_schema) => AshRules.Ir.FactSchema.t(),
          optional(:context) => AshCompliance.Layering.context(),
          optional(:warnings) => [map()],
          optional(atom()) => term()
        }

  @callback gather(opts :: keyword()) :: {:ok, gathered()} | {:error, String.t() | [String.t()]}

  @callback revision(gathered(), Resolution.t()) :: String.t()

  @callback lineage(gathered(), Resolution.t()) :: term()

  @optional_callbacks revision: 2, lineage: 2
end
