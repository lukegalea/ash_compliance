# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Resources.RuleSetRevision.Changes.RefuseAuthors do
  @moduledoc """
  Refuses to put a revision into force for anybody who wrote it (`AshCompliance.Authorship`).

  One hook, outside `RetirePredecessor`'s, so that a refusal comes before the revision in
  force is retired. `AshCompliance.Changes.WriteScope` attaches its own hook after this one
  and so answers first: another organization's revision is not found, and nothing is said of
  its authors.

  It goes by the stored authors and the actor the action runs with, whatever the record in
  hand says and whatever `authorize?:` is. With no setting it attaches nothing.

  Temporal-safe: authors are the same in every period of a revision.
  """

  use Ash.Resource.Change

  alias AshCompliance.Authorship
  alias AshCompliance.Resources.RuleSetRevision

  @impl true
  def temporal_safe?(_opts), do: true

  @impl true
  def change(changeset, _opts, _context) do
    if Authorship.configured(),
      do: Ash.Changeset.around_transaction(changeset, &hold/2, prepend?: true),
      else: changeset
  end

  defp hold(changeset, callback) do
    actor = get_in(changeset.context, [:private, :actor])

    case Authorship.refusal(stored(changeset), actor) do
      nil -> callback.(changeset)
      reason -> {:error, Authorship.Refused.exception(reason: reason)}
    end
  end

  # A row that is not there has no authors on record, which refuses a person. As of now, or
  # as of the write for a revision drafted at a later instant.
  defp stored(changeset) do
    opts = [authorize?: false, not_found_error?: false]

    Ash.get!(RuleSetRevision, changeset.data.id, opts) ||
      Ash.get!(RuleSetRevision, changeset.data.id, [as_of: changeset.as_of] ++ opts) ||
      %{author_ids: nil}
  end
end
