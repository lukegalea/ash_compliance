# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.ReadScope do
  @moduledoc """
  Which organization's compliance rows an actor reads.

  The resources live in this package, so a host cannot add a policy to them. It names one
  module instead, and every authorized read of every `ash_compliance` resource is filtered
  by its answer:

      config :ash_compliance, read_scope: MyApp.ComplianceReadScope

      defmodule MyApp.ComplianceReadScope do
        @behaviour AshCompliance.ReadScope

        @impl true
        def organization(%MyApp.SystemActor{}), do: :every
        def organization(%MyApp.User{organization_id: id}) when is_binary(id), do: {:ok, id}
        def organization(_nobody), do: :none
      end

  The host says which organization the actor reads in. The package says which of its rows
  are that organization's (`AshCompliance.Checks.ReadScope`):

    * a row that carries the organization's id;
    * a shared row: a catalog, control, profile, control mapping or rule set revision whose
      `organization_id` is `nil` belongs to every organization;
    * a catalog version, control revision or profile revision, when its catalog, control or
      profile is one of those.

  Any other row is filtered out, so a list is shorter and a lookup by id finds nothing.

  It says whose rows these are, and nothing about whether this actor may look at compliance
  at all. That stays the host's decision, in front of the read. Writes are not scoped.

  With no module configured every read is open, as it is without this setting. A read made
  with `authorize?: false` is not filtered: that is how the package's own machinery reads.
  A read that is authorized and names no actor reaches the callback with `nil`.

  The answer is asked for once per read. It should come from what the actor already
  carries, not from a query.
  """

  @typedoc """
  The organization an actor reads in, `:every` for one that reads across organizations (a
  host's own machinery), or `:none` for one that reads no row at all.
  """
  @type scope :: {:ok, Ecto.UUID.t()} | :every | :none

  @doc "The organization `actor` reads in."
  @callback organization(actor :: term()) :: scope()

  @doc "The configured module, or `nil` when reads are open."
  @spec configured() :: module() | nil
  def configured, do: Application.get_env(:ash_compliance, :read_scope)

  @doc "What the configured module answers for `actor`; `:every` when none is configured."
  @spec organization(term()) :: scope()
  def organization(actor) do
    case configured() do
      nil -> :every
      module -> module.organization(actor)
    end
  end
end
