# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Resources.PolicyBundle.Warnings do
  @moduledoc false

  # Calculation: what the rule sets the bundle was compiled from left to their
  # order (`AshCompliance.Compiler.bundle_warnings/1`).

  use Ash.Resource.Calculation

  @impl true
  def load(_query, _opts, _context), do: [:manifest_revision, :organization_id]

  @impl true
  def calculate(records, _opts, _context),
    do: Enum.map(records, &AshCompliance.Compiler.bundle_warnings/1)
end
