# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Resource do
  @moduledoc false

  # Shared resource scaffolding: every AshCompliance resource resolves its
  # Ecto repo and table name at compile time from application env, so hosts
  # wire their own repo without forking the resources:
  #
  #     config :ash_compliance, repo: MyApp.Repo, table_prefix: "ash_compliance_"
  #
  # Same pattern as AshEvents.Projections.InternalResource.
  #
  # Every resource carries the policy authorizer and one read policy,
  # `AshCompliance.Checks.ReadScope`: open until a host configures
  # `:read_scope`, and then filtered to the organization the actor reads in.
  # One write policy, `AshCompliance.Checks.WriteScope`, works the same way with
  # `:write_scope`: open until it is configured, and then held to the
  # organization the actor writes in. `AshCompliance.Changes.WriteScope` does
  # its part in the action, on every resource. A resource that declares its own
  # write policies (`writes: :declared`) has no such policy: the two whose rows
  # stand as an approval on record, `ApprovalAttempt` and `PolicyOverride`,
  # refuse every write from an actor. `extensions:` is passed through.

  defmacro __using__(opts) do
    table_suffix = Keyword.fetch!(opts, :table)

    writes =
      case Keyword.get(opts, :writes, :open) do
        :declared ->
          nil

        :open ->
          quote do
            policy action_type([:create, :update, :destroy, :action]) do
              authorize_if(AshCompliance.Checks.WriteScope)
            end
          end
      end

    quote do
      @repo Application.compile_env(:ash_compliance, :repo, AshCompliance.TestRepo)

      @table Application.compile_env(:ash_compliance, :table_prefix, "ash_compliance_") <>
               unquote(table_suffix)

      use Ash.Resource,
        domain: AshCompliance.Domain,
        data_layer: AshPostgres.DataLayer,
        extensions: unquote(Keyword.get(opts, :extensions, [])),
        authorizers: [Ash.Policy.Authorizer]

      postgres do
        table(@table)
        repo(@repo)
      end

      policies do
        policy action_type(:read) do
          authorize_if(AshCompliance.Checks.ReadScope)
        end

        unquote(writes)
      end

      changes do
        change(AshCompliance.Changes.WriteScope, on: [:create, :update, :destroy])
      end
    end
  end
end
