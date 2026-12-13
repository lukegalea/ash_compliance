# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.WriteScope do
  @moduledoc """
  Which organization's compliance rows an actor writes.

  The counterpart of `AshCompliance.ReadScope`, with the same callback and the same
  answers. The host names one module, and every authorized write of every `ash_compliance`
  resource is held to its answer. A host whose people write where they read names the same
  module twice:

      config :ash_compliance,
        read_scope: MyApp.ComplianceScope,
        write_scope: MyApp.ComplianceScope

      defmodule MyApp.ComplianceScope do
        @behaviour AshCompliance.WriteScope

        @impl true
        def organization(%MyApp.SystemActor{}), do: :every
        def organization(%MyApp.User{organization_id: id}) when is_binary(id), do: {:ok, id}
        def organization(_nobody), do: :none
      end

  One module names one of the two behaviours: the callback is the same. A host where some
  people read and do not write gives `:write_scope` a module of its own, which answers
  `:none` for them.

  With no module configured, writes are the host's to guard, as they were before the setting
  existed. Set both: an actor with a write scope and no read scope can still read every
  organization's rows.

  ## What an actor bound to one organization may write

  The host answers `{:ok, id}`. Then, for creates, updates, destroys, upserts, bulk writes
  and writes nested in another action:

    * **A new row is the organization's.** Leave `organization_id` out and the row gets the
      scope's. Name another organization, or `nil`, and the write is refused. It is never
      corrected.
    * **A changed row must already be the organization's**, as the database has it and not as
      the record in hand says; the action's steps then work on the stored fields. Another
      organization's row and a row that does not exist get
      the same `Ash.Error.Query.NotFound`, before any step of the action reads or writes.
    * **A reference must be one the organization can see**: its own row or a shared one. Any
      other id gets that same `NotFound`, whether or not a row has it.
    * **A row with no organization is not theirs to write.** Shared rows are everyone's to
      read, so only an actor answered `:every` creates or changes one. A version or revision
      changes the catalog, control or profile it is added to, so a shared one takes new ones
      only from `:every` too. A private control or profile may point to a shared catalog.
    * **An upsert** must match on something that includes the organization, so that the row it
      would change is the organization's own.
    * **A row's own id** is not the caller's to choose, on a create or an update. A bulk
      create cannot tell an id that a step set from its own, so it gives each row a new one.
    * **A relationship managed through one of these actions** is refused; write the two rows
      one after the other.
    * **A generic action** is refused. The package has none today.

  An actor answered `:none` writes nothing. The checks ask the database, so they run in the
  action and not in the policy: `Ash.can?/3` answers from the changeset and the record it is
  given, and an action it allows can still be refused for a reference.

  `AshCompliance.Resources.ApprovalAttempt` and `AshCompliance.Resources.PolicyOverride`
  refuse every write from an actor, whatever the scope answers.

  A bulk update or destroy under the scope runs one row at a time. `strategy: :atomic`
  alone is refused for an actor bound to one organization; pass `:stream`. Leave Ash's
  `authorize_with` and `authorize_query?` options at their defaults when you give a bulk
  write a query: the other values ask Ash to say which rows it held back.

  ## The package's own writes

  A write made with `authorize?: false` is not scoped. That is how the projector, the
  workers and the steps inside an action write, and how a host's seeds and jobs do. It is an
  option of the call and nothing in a request's parameters sets it. It is also the default of
  the functions outside the domain that take `:actor` and `:authorize?`
  (`AshCompliance.AccessReview`, `AshCompliance.Oscal` and others): passing them an `:actor`
  is not enough, pass `authorize?: true` too. A job that has an actor of its own can be
  answered `:every` instead.

  `AshCompliance.Processes.Approval` writes its record of an approval that way too, for the
  organization it is given and whoever the actor is, so the host checks that one itself.

  The modules given to `compile_policy_bundle` as `:source` and `:scheme` are the host's
  code. They decide which rules go in the bundle, so they are not for a caller to choose.

  ## When the setting is missing or wrong

  A misspelled key is no setting, so a host with tenants should assert in its own tests that
  `configured/0` is its module. A value that is not a module with `organization/1` raises on
  the first write, and so does a callback that raises; nothing is written. An answer outside
  `t:AshCompliance.ReadScope.scope/0` reads as `:none`. A write that names no actor reaches
  the callback with `nil`.

  The callback runs in a policy check and can run more than once for one write, so it should
  answer from what the actor already carries, not from a query.
  """

  alias AshCompliance.ReadScope

  @doc "The organization `actor` writes in."
  @callback organization(actor :: term()) :: ReadScope.scope()

  @doc "The configured module, or `nil` when writes are the host's to guard."
  @spec configured() :: module() | nil
  def configured, do: Application.get_env(:ash_compliance, :write_scope)

  @doc """
  What the configured module answers for `actor`; `:every` when none is configured.

  An answer outside `t:AshCompliance.ReadScope.scope/0` is `:none`.
  """
  @spec organization(term()) :: ReadScope.scope()
  def organization(actor) do
    case configured() do
      nil -> :every
      module -> actor |> module.organization() |> ReadScope.checked()
    end
  end
end
