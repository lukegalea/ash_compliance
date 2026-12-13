# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Checks.ReadScope do
  @moduledoc """
  The row is one of the organization the actor reads in (`AshCompliance.ReadScope`).

  On the read policy of every `ash_compliance` resource. It narrows a read, and refuses one
  only for an actor who reads in no organization. It does not query: the organization is the host's answer about the
  actor, and the rest is the filter below, run by the database with the read.

  A resource that neither carries an `organization_id` nor has a parent named here matches
  no row for an actor bound to one organization.
  """

  use Ash.Policy.FilterCheck

  alias AshCompliance.ReadScope
  alias AshCompliance.Resources.{Catalog, CatalogVersion, Control, ControlRevision}
  alias AshCompliance.Resources.{Profile, ProfileRevision}

  @impl true
  def describe(_opts), do: "the row is in the organization the actor reads in"

  @impl true
  def filter(actor, %{resource: resource}, _opts) do
    case ReadScope.organization(actor) do
      :every -> true
      {:ok, organization_id} -> rows(resource, organization_id)
      :none -> false
    end
  end

  defp rows(CatalogVersion, id) do
    expr(
      exists(
        Catalog,
        id == parent(catalog_id) and (is_nil(organization_id) or organization_id == ^id)
      )
    )
  end

  defp rows(ControlRevision, id) do
    expr(
      exists(
        Control,
        id == parent(control_id) and (is_nil(organization_id) or organization_id == ^id)
      )
    )
  end

  defp rows(ProfileRevision, id) do
    expr(
      exists(
        Profile,
        id == parent(profile_id) and (is_nil(organization_id) or organization_id == ^id)
      )
    )
  end

  defp rows(resource, id) do
    case Ash.Resource.Info.attribute(resource, :organization_id) do
      nil -> false
      %{allow_nil?: true} -> expr(is_nil(organization_id) or organization_id == ^id)
      _required -> expr(organization_id == ^id)
    end
  end
end
