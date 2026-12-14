# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Changes.WriteScope do
  @moduledoc false

  # Holds a write to the organization its actor writes in (`AshCompliance.WriteScope`).
  #
  # On every create, update and destroy of every resource, after the action's own changes.
  # It attaches one hook, outermost, so that it answers before any step of the action reads
  # or writes a row: `RetirePredecessor` and `Processes.Gate` both act before the write
  # itself. The hook reads the actor the action runs with, not the one the changeset was
  # built with. A second check runs last before the write, on what the action's own steps
  # have put in the row since.
  #
  # With no scope configured it attaches nothing, and the action is the one it always was.

  use Ash.Resource.Change

  alias AshCompliance.Resources
  alias AshCompliance.WriteScope
  alias AshCompliance.WriteScope.Refused

  # What a uuid attribute or argument points to. One that is not named here is refused for
  # an actor bound to one organization, whatever it holds.
  @references %{
    catalog_id: Resources.Catalog,
    control_id: Resources.Control,
    profile_id: Resources.Profile,
    profile_revision_id: Resources.ProfileRevision,
    profile_revision_ids: Resources.ProfileRevision,
    rule_set_revision_ids: Resources.RuleSetRevision,
    based_on_id: Resources.RuleSetRevision,
    active_policy_bundle_id: Resources.PolicyBundle,
    campaign_id: Resources.AccessReviewCampaign,
    row_id: Resources.AccessReviewRow
  }

  # A row with no `organization_id` column is its parent's.
  @parents %{
    Resources.CatalogVersion => :catalog_id,
    Resources.ControlRevision => :control_id,
    Resources.ProfileRevision => :profile_id
  }

  @doc "What the uuid field `name` points to, or `nil`."
  def reference(name), do: Map.get(@references, name)

  @doc "The fields of `resource` and `action` that hold the id of another row."
  def reference_fields(resource, action) do
    attributes = Ash.Resource.Info.attributes(resource)
    keys = [:organization_id | Ash.Resource.Info.primary_key(resource)]

    for %{name: name, type: type} <- attributes ++ action.arguments,
        type in [
          Ash.Type.UUID,
          {:array, Ash.Type.UUID},
          Ash.Type.UUIDv7,
          {:array, Ash.Type.UUIDv7}
        ],
        name not in keys,
        uniq: true,
        do: name
  end

  @doc "Whether the hook is on `changeset`."
  def attached?(changeset), do: (&__MODULE__.hold/2) in changeset.around_transaction

  @doc "Whether a create names `organization_id`, or leaves it to the scope."
  def names?(changeset, organization_id) do
    case Map.fetch(changeset.attributes, :organization_id) do
      {:ok, ^organization_id} -> true
      {:ok, _other} -> false
      :error -> not Ash.Changeset.changing_attribute?(changeset, :organization_id)
    end
  end

  # It asks the database about the write's own instant and about now, and takes neither from
  # the caller.
  @impl true
  def temporal_safe?(_opts), do: true

  @impl true
  def change(changeset, _opts, context) do
    if WriteScope.configured() == nil or context.authorize? == false do
      changeset
    else
      changeset
      |> placed(context.actor)
      |> quiet()
      |> Ash.Changeset.around_transaction(&__MODULE__.hold/2, prepend?: true)
    end
  end

  # A create that names no organization is the scope's. It is set here because Ash asks for
  # a required attribute when the changeset is built; `hold/2` checks it when it runs.
  defp placed(%{action_type: :create} = changeset, actor) do
    with true <- unplaced?(changeset),
         {:ok, organization_id} <- WriteScope.organization(actor) do
      Ash.Changeset.force_change_attribute(changeset, :organization_id, organization_id)
    else
      _ -> changeset
    end
  end

  defp placed(changeset, _actor), do: changeset

  defp unplaced?(%{resource: resource} = changeset) do
    Ash.Resource.Info.attribute(resource, :organization_id) != nil and
      not Map.has_key?(changeset.attributes, :organization_id) and
      not Ash.Changeset.changing_attribute?(changeset, :organization_id) and
      :organization_id not in changeset.invalid_keys
  end

  @impl true
  def atomic(changeset, _opts, context) do
    if WriteScope.configured() == nil or context.authorize? == false or
         WriteScope.organization(context.actor) == :every,
       do: {:ok, changeset},
       else: {:not_atomic, "a write held to one organization checks each row"}
  end

  # The hook is right inside a caller's transaction, so Ash's warning about transaction
  # hooks would say nothing of use. It stays for an action that has hooks of its own.
  defp quiet(
         %{around_transaction: [], before_transaction: [], after_transaction: []} = changeset
       ),
       do: Ash.Changeset.set_context(changeset, %{warn_on_transaction_hooks?: false})

  defp quiet(changeset), do: changeset

  @doc false
  def hold(changeset, callback) do
    private = Map.get(changeset.context, :private, %{})

    if Map.get(private, :authorize?) == false do
      callback.(changeset)
    else
      case WriteScope.organization(Map.get(private, :actor)) do
        :every ->
          callback.(changeset)

        {:ok, organization_id} ->
          held(changeset, organization_id, callback)

        :none ->
          refused(changeset, "this caller writes in no organization")
      end
    end
  end

  defp held(changeset, organization_id, callback) do
    with {:ok, changeset} <- own_row(changeset, organization_id),
         changeset = new_id(changeset),
         :ok <- own_id(changeset),
         :ok <- own_match(changeset),
         {:ok, changeset} <- in_organization(changeset, organization_id),
         references = references(changeset),
         :ok <- visible(references, changeset, organization_id) do
      changeset
      |> Ash.Changeset.before_action(&settled(&1, organization_id, references))
      |> callback.()
    end
  end

  # Last before the write. The action's steps may have set a field since the first check.
  defp settled(changeset, organization_id, checked) do
    with :ok <- own_id(changeset),
         :ok <- plain(changeset),
         {:ok, changeset} <- in_organization(changeset, organization_id),
         :ok <- visible(references(changeset) -- checked, changeset, organization_id) do
      changeset
    else
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
    end
  end

  # An update or a destroy: the row as the database has it, not as the record says. The
  # steps of the action read the record, so it gets the stored row's fields.
  defp own_row(%{action_type: :create} = changeset, _organization_id), do: {:ok, changeset}

  defp own_row(%{resource: resource, data: data} = changeset, organization_id) do
    key = Map.take(data, Ash.Resource.Info.primary_key(resource))

    row = row(resource, key, changeset)

    case row && owner_of(row, changeset) do
      {:ok, ^organization_id} -> {:ok, %{changeset | data: as_stored(data, row)}}
      {:ok, nil} -> refused(changeset, "the row belongs to every organization")
      _another_or_none -> not_found(resource, key)
    end
  end

  defp as_stored(data, %resource{} = row) do
    names = for attribute <- Ash.Resource.Info.attributes(resource), do: attribute.name
    Map.merge(data, Map.take(row, names))
  end

  # A bulk create does not note which fields have their default, so an id that a step set
  # looks like one that Ash made. The row gets a new one, noted as `own_id/1` expects.
  defp new_id(%{action_type: :create, context: %{bulk_create: _}} = changeset) do
    for %{name: name, default: default} when is_function(default, 0) <-
          Ash.Resource.Info.attributes(changeset.resource),
        name in Ash.Resource.Info.primary_key(changeset.resource),
        reduce: changeset do
      changeset ->
        changeset = Ash.Changeset.force_change_attribute(changeset, name, default.())
        %{changeset | defaults: [name | changeset.defaults]}
    end
  end

  defp new_id(changeset), do: changeset

  # No caller chooses a row's id. An upsert with no identity matches on it, and a hook
  # cannot tell that from a plain create; and a taken id would say that a row has it.
  defp own_id(changeset) do
    if Enum.any?(Ash.Resource.Info.primary_key(changeset.resource), &given?(changeset, &1)),
      do: refused(changeset, "a row's id is not for this caller to choose"),
      else: :ok
  end

  defp given?(changeset, name),
    do: Map.has_key?(changeset.attributes, name) and name not in changeset.defaults

  # An upsert changes the row its identity matches, so the identity must say whose that is.
  defp own_match(%{action_type: :create, resource: resource, action: action} = changeset) do
    identity =
      get_in(changeset.context, [:private, :upsert_identity]) || action.upsert_identity

    if is_nil(identity) or Enum.any?(identity_keys(resource, identity), &owning?(resource, &1)),
      do: :ok,
      else: refused(changeset, "an upsert must match on the organization")
  end

  defp own_match(_changeset), do: :ok

  defp identity_keys(resource, name) do
    case Ash.Resource.Info.identity(resource, name) do
      %{keys: keys} -> keys
      nil -> []
    end
  end

  # The organization, or a parent that is checked to be the organization's.
  defp owning?(resource, key),
    do: key in [:organization_id, :campaign_id, Map.get(@parents, resource)]

  defp in_organization(%{resource: resource} = changeset, organization_id) do
    cond do
      is_nil(Ash.Resource.Info.attribute(resource, :organization_id)) ->
        {:ok, changeset}

      not names?(changeset, organization_id) ->
        refused(changeset, "organization_id is not the organization this caller writes in")

      changeset.action_type == :create ->
        {:ok, Ash.Changeset.force_change_attribute(changeset, :organization_id, organization_id)}

      true ->
        {:ok, changeset}
    end
  end

  # An expression or a managed relationship sets its field in the database, after this.
  defp plain(%{resource: resource, action: action} = changeset) do
    key = Ash.Resource.Info.primary_key(resource)
    fields = [:organization_id | key] ++ reference_fields(resource, action)
    expressions = Keyword.keys(changeset.atomics) ++ Keyword.keys(changeset.create_atomics)

    cond do
      changeset.relationships != %{} ->
        refused(changeset, "a relationship cannot be managed through this action")

      Enum.any?(fields, &(&1 in expressions)) ->
        refused(changeset, "an id must be a value")

      true ->
        :ok
    end
  end

  defp references(%{resource: resource, action: action} = changeset) do
    for name <- reference_fields(resource, action),
        id <- List.wrap(value(changeset, name)),
        uniq: true,
        do: {name, id}
  end

  defp value(changeset, name) do
    List.wrap(Map.get(changeset.attributes, name)) ++
      List.wrap(Map.get(changeset.arguments, name))
  end

  defp visible(references, changeset, organization_id) do
    Enum.find_value(references, :ok, fn {name, id} ->
      case visible?(name, id, changeset, organization_id) do
        :ok -> nil
        error -> error
      end
    end)
  end

  defp visible?(name, id, %{resource: resource} = changeset, organization_id) do
    target = reference(name)

    case target && owner(target, %{id: id}, changeset) do
      {:ok, ^organization_id} ->
        :ok

      {:ok, nil} ->
        if Map.get(@parents, resource) == name,
          do: refused(changeset, "#{name} belongs to every organization"),
          else: :ok

      _another_or_none ->
        not_found(target || resource, %{id: id})
    end
  end

  # Whose the row is: `{:ok, organization_id}`, `{:ok, nil}` for a shared one, or `:none`.
  defp owner(resource, key, changeset) do
    case row(resource, key, changeset) do
      nil -> :none
      row -> owner_of(row, changeset)
    end
  end

  defp owner_of(%resource{} = row, changeset) do
    case Map.fetch(@parents, resource) do
      {:ok, parent} -> owner(reference(parent), %{id: Map.get(row, parent)}, changeset)
      :error -> Map.fetch(row, :organization_id)
    end
  end

  # A temporal row is looked for at the write's instant and then now. Whose it is never
  # changes, so either answers.
  defp row(resource, key, changeset) do
    if Enum.any?(Map.values(key), &is_nil/1) do
      nil
    else
      resource |> instants(changeset) |> Enum.find_value(&row_at(resource, key, &1))
    end
  end

  defp instants(resource, changeset) do
    case {Ash.Resource.Info.temporal?(resource), changeset.as_of} do
      {true, %DateTime{} = instant} -> [[as_of: instant], []]
      _ -> [[]]
    end
  end

  # Trusted machinery: whether the row exists is what the caller may not be told, so the
  # question is asked on the package's behalf and only the answer's refusal leaves here.
  defp row_at(resource, key, opts),
    do: Ash.get!(resource, key, [authorize?: false, not_found_error?: false] ++ opts)

  defp not_found(resource, key),
    do: {:error, Ash.Error.Query.NotFound.exception(resource: resource, primary_key: key)}

  defp refused(changeset, reason),
    do: {:error, Refused.exception(resource: changeset.resource, reason: reason)}
end
