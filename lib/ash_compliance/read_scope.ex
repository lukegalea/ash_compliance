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

  Any other row is filtered out, so a list is shorter and a lookup by id finds nothing. An
  actor who reads in no organization is refused with `Ash.Error.Forbidden`, unless the host
  sets Ash's `:no_filter_static_forbidden_reads?` to false, and then reads no row.

  It says whose rows these are, and nothing about whether this actor may look at compliance
  at all. That stays the host's decision, in front of the read.

  ## Writes have a scope of their own

  This setting covers reads. `AshCompliance.WriteScope` holds writes to the organization the
  actor writes in, with the same callback; a host with tenants sets both. Until
  `:write_scope` is configured, writes are the host's to guard: a create takes the
  `organization_id` it is given, an update acts on the record it is given, and some writes
  return a row (`compile_policy_bundle` the compiled rules, `upsert_finding_grain` the finding
  at that grain). The host then checks, before a write, that the organization is the actor's.
  That includes the one in the route's path, when `AshCompliance.Web.RulesetEditorLive` is
  given no `:organization` and takes it from there.

  ## A row with no organization is everyone's

  On the five resources above, leaving `organization_id` out of a write publishes the row to
  every organization, and so does `AshCompliance.Oscal.import_catalog/2` without
  `:organization_id`. Under a write scope that takes an actor who writes across
  organizations; for anyone else a row left without one is their organization's. The row is shared whatever it points to: a control with no organization
  is shared even when its catalog is private. A revision added to a shared catalog, control
  or profile is shared with it.

  ## Reads it does not filter

  A read made with `authorize?: false` is not filtered. That is how the package's own
  machinery reads, and it is the default of the functions outside the domain that take
  `:actor` and `:authorize?` (`AshCompliance.Oscal`, `AshCompliance.Ownership.Package` and
  others): passing them an `:actor` is not enough, pass `authorize?: true` too.

  `AshCompliance.status_for/2` evaluates the bundle of the `:organization` it is given,
  whoever asks, so the host gives it the organization it has checked.

  ## When the setting is missing or wrong

  With no module configured every read is open. A misspelled key is no setting, so a host
  with tenants should assert in its own tests that `configured/0` is its module. A value that
  is not a module with `organization/1` raises on the first read, and an answer outside
  `t:scope/0` reads as `:none`.

  A read that is authorized and names no actor reaches the callback with `nil`. The callback
  can be called more than once for one read, so it should answer from what the actor already
  carries, not from a query. Filtering needs a SAT solver in the host, as any Ash filter
  policy does: `:picosat_elixir` or `:simple_sat`.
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

  @doc """
  What the configured module answers for `actor`; `:every` when none is configured.

  An answer outside `t:scope/0` is `:none`. The id is cast, so that nothing but a UUID
  reaches the filter: an expression there would be evaluated, not compared.
  """
  @spec organization(term()) :: scope()
  def organization(actor) do
    case configured() do
      nil -> :every
      module -> actor |> module.organization() |> checked()
    end
  end

  @doc false
  @spec checked(term()) :: scope()
  def checked(:every), do: :every

  def checked({:ok, id}) do
    case Ecto.UUID.cast(id) do
      {:ok, organization_id} -> {:ok, organization_id}
      :error -> :none
    end
  end

  def checked(_none), do: :none
end
