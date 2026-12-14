# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Resources.RuleSetRevision.Changes.RecordAuthors do
  @moduledoc """
  Records who wrote a draft (`AshCompliance.Authorship`): whoever drafts it, and the authors
  of every revision it was made from that has never been in force.

  The revision named in `based_on_id` must be the organization's own or a shared one, with or
  without the setting. Another organization's reads as not found.

  Temporal-safe: authors are the same in every period of a revision, so the sources are read
  as they are now.
  """

  use Ash.Resource.Change

  alias AshCompliance.Authorship
  alias AshCompliance.Resources.RuleSetRevision

  require Ash.Query

  # `active` and `retired` are the statuses of a revision that has been in force.
  @never_in_force [:draft, :validated, :approved, :revoked]

  @impl true
  def temporal_safe?(_opts), do: true

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      with {:ok, source} <- source(changeset),
           :ok <- new_row(changeset) do
        record(changeset, source)
      else
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end)
  end

  defp source(changeset) do
    organization_id = Ash.Changeset.get_attribute(changeset, :organization_id)

    case Ash.Changeset.get_attribute(changeset, :based_on_id) do
      nil ->
        {:ok, nil}

      id ->
        # Trusted machinery: whose the row is decides the answer, and only that leaves here.
        case Ash.get!(RuleSetRevision, id, authorize?: false, not_found_error?: false) do
          %{organization_id: owner} = source when owner in [nil, organization_id] ->
            {:ok, source}

          _none_or_another_organization ->
            {:error,
             Ash.Error.Query.NotFound.exception(
               resource: RuleSetRevision,
               primary_key: %{id: id}
             )}
        end
    end
  end

  # An upsert would put new rules, and new authors, on a row that has its own. Ash notes
  # `upsert?: true` on every create, so it is the identity that tells: one without matches on
  # the row's id, which is new.
  defp new_row(changeset) do
    if Authorship.configured() && get_in(changeset.context, [:private, :upsert_identity]),
      do: {:error, "a revision is never changed: draft a new one"},
      else: :ok
  end

  defp record(changeset, source) do
    # The actor the action runs with, not the one the changeset was built with.
    case Authorship.who(get_in(changeset.context, [:private, :actor])) do
      :unknown -> changeset
      :system -> put(changeset, [], source)
      {_person_or_automation, ids} -> put(changeset, ids, source)
    end
  end

  defp put(changeset, ids, source) do
    inherited =
      for %{status: status, author_ids: authors} <- [source | same_rules(changeset)],
          status in @never_in_force,
          author <- authors || [],
          do: author

    Ash.Changeset.force_change_attribute(changeset, :author_ids, Enum.uniq(ids ++ inherited))
  end

  # `content_hash` is the caller's word, so the hash of the rules themselves is asked for too.
  defp same_rules(changeset) do
    organization_id = Ash.Changeset.get_attribute(changeset, :organization_id)
    rules_json = Ash.Changeset.get_attribute(changeset, :rules_json)
    hashes = [Ash.Changeset.get_attribute(changeset, :content_hash) | computed(rules_json)]

    RuleSetRevision
    |> Ash.Query.filter(rules_json == ^rules_json or content_hash in ^hashes)
    |> Ash.Query.filter(status in ^@never_in_force)
    |> in_organization(organization_id)
    |> Ash.Query.select([:id, :status, :author_ids])
    |> Ash.read!(authorize?: false)
  end

  defp in_organization(query, nil), do: Ash.Query.filter(query, is_nil(organization_id))
  defp in_organization(query, id), do: Ash.Query.filter(query, organization_id == ^id)

  defp computed(rules_json) do
    case AshRules.Ir.decode(rules_json) do
      {:ok, bundle} -> [bundle.content_hash]
      {:error, _errors} -> []
    end
  end
end
