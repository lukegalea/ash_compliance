# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Repo.Migrations.RuleSetAuthors do
  @moduledoc """
  `author_ids` and `based_on_id` on rule set revisions: who wrote a revision, and which one
  it was made from. Both are nullable, and a `NULL` in `author_ids` says that nobody knows,
  which is what is true of every existing row.

  Hand-maintained, like the rest of this directory; the DDL mirrors a nullable text array and
  a nullable uuid attribute.
  """

  use Ecto.Migration

  def up do
    alter table(:ash_compliance_rule_set_revisions) do
      add :author_ids, {:array, :text}
      add :based_on_id, :uuid
    end
  end

  def down do
    alter table(:ash_compliance_rule_set_revisions) do
      remove :based_on_id
      remove :author_ids
    end
  end
end
