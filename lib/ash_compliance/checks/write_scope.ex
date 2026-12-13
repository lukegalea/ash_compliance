# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Checks.WriteScope do
  @moduledoc """
  The write is in the organization the actor writes in (`AshCompliance.WriteScope`).

  On the write policy of every `ash_compliance` resource that takes writes from an actor. It
  does not query. It answers what the changeset alone can say: a create names the actor's
  organization or none, and for `Ash.can?/3` an update or destroy is filtered to the actor's
  own rows. What needs the database, `AshCompliance.Changes.WriteScope` checks in the
  action, so this check refuses a changeset that does not carry it, and every generic action.
  """

  use Ash.Policy.FilterCheck

  alias AshCompliance.Changes
  alias AshCompliance.Resources.{Catalog, CatalogVersion, Control, ControlRevision}
  alias AshCompliance.Resources.{Profile, ProfileRevision}
  alias AshCompliance.WriteScope

  @impl true
  def describe(_opts), do: "the row is in the organization the actor writes in"

  @impl true
  def filter(actor, authorizer, _opts) do
    case WriteScope.organization(actor) do
      :every -> true
      {:ok, organization_id} -> write(authorizer.subject, organization_id)
      :none -> false
    end
  end

  defp write(%Ash.Changeset{} = changeset, id) do
    cond do
      not Changes.WriteScope.attached?(changeset) -> false
      changeset.action_type == :create -> Changes.WriteScope.names?(changeset, id)
      running?(changeset) -> true
      true -> rows(changeset.resource, id)
    end
  end

  defp write(_generic_action, _id), do: false

  # An update or destroy that is about to run, and not an `Ash.can?`. The hook looks the row
  # up and answers for one that is not the actor's as it does for one that is not there; a
  # refusal here would come first and say something else.
  defp running?(changeset),
    do: get_in(changeset.context, [:private, :pre_flight_authorization?]) == false

  defp rows(CatalogVersion, id),
    do: expr(exists(Catalog, id == parent(catalog_id) and organization_id == ^id))

  defp rows(ControlRevision, id),
    do: expr(exists(Control, id == parent(control_id) and organization_id == ^id))

  defp rows(ProfileRevision, id),
    do: expr(exists(Profile, id == parent(profile_id) and organization_id == ^id))

  defp rows(resource, id) do
    if Ash.Resource.Info.attribute(resource, :organization_id),
      do: expr(organization_id == ^id),
      else: false
  end
end
