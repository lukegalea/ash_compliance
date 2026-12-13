# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.WriteScope.Refused do
  @moduledoc """
  A write outside the organization the actor writes in (`AshCompliance.WriteScope`).

  It says only what the caller already knows: what they named, or that a row is shared.
  Anything else reads as `Ash.Error.Query.NotFound`.
  """

  use Splode.Error, fields: [:resource, :reason], class: :forbidden

  @impl true
  def message(%{resource: resource, reason: reason}),
    do: "#{inspect(resource)}: #{reason}"
end
