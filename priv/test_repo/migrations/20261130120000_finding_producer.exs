# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.Repo.Migrations.FindingProducer do
  @moduledoc """
  `producer` on findings: the evidence producer whose own failure a finding records.
  Nullable, so existing findings keep their meaning (no producer named).

  Hand-maintained, like the rest of this directory; the DDL mirrors a nullable string
  attribute.
  """

  use Ecto.Migration

  def up do
    alter table(:ash_compliance_findings) do
      add :producer, :text
    end
  end

  def down do
    alter table(:ash_compliance_findings) do
      remove :producer
    end
  end
end
