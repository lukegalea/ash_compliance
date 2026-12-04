# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.EvidenceFailureTest do
  @moduledoc """
  The open/resolve pair a producer files its own failures with, on its own:
  an open failure keeps its first-seen time, stops the producer's evidence
  counting, and is resolved only by what the caller says matches.
  """

  use AshCompliance.DataCase, async: false

  alias AshCompliance.Evidence.Failure
  alias AshCompliance.Ownership.Freshness

  @t1 ~U[2026-12-03 06:00:00.000000Z]
  @t2 ~U[2026-12-04 06:00:00.000000Z]

  setup do
    org = Ecto.UUID.generate()

    %{
      org: org,
      grain: %{
        organization_id: org,
        control_id: "CC7.2",
        subject_type: "integrity_check",
        subject_id: "audit-log"
      }
    }
  end

  defp open(grain, now, opts \\ []) do
    Failure.open(
      grain,
      Keyword.merge(
        [producer: "module:Checker", gap: "check_failed", explanation: "hash mismatch", now: now],
        opts
      )
    )
  end

  test "open keeps the first-seen time, and the open failure stops the producer counting",
       %{grain: grain, org: org} do
    assert {:ok, first} = open(grain, @t1)
    assert first.status == :noncompliant and first.severity == :high
    assert first.first_seen_at == @t1 and first.last_seen_at == @t1
    assert first.producer == "module:Checker" and first.gap == "check_failed"

    assert {:ok, again} = open(grain, @t2, severity: :critical)
    assert again.id == first.id
    assert again.first_seen_at == @t1 and again.last_seen_at == @t2
    assert again.severity == :critical

    {:ok, findings} = AshCompliance.Domain.findings_for_organization(org, authorize?: false)
    assert Freshness.failing(findings) == %{"CC7.2" => ["module:Checker"]}

    assert {:ok, resolved} = Failure.resolve(grain, now: @t2, explanation: "verified again")
    assert resolved.resolved_at == @t2 and resolved.explanation == "verified again"
    assert resolved.status == :noncompliant

    {:ok, findings} = AshCompliance.Domain.findings_for_organization(org, authorize?: false)
    assert Freshness.failing(findings) == %{}

    # Reopening clears the resolution.
    assert {:ok, %{resolved_at: nil}} = open(grain, @t2)
  end

  test "resolve touches only an open finding that matches", %{grain: grain} do
    assert {:ok, nil} = Failure.resolve(grain, now: @t1)

    {:ok, _} = open(grain, @t1)
    assert {:ok, nil} = Failure.resolve(grain, now: @t2, producer: "module:Other")
    assert {:ok, nil} = Failure.resolve(grain, now: @t2, gaps: ["something_else"])

    assert {:ok, %{resolved_at: @t2}} =
             Failure.resolve(grain, now: @t2, producer: "module:Checker", gaps: ["check_failed"])

    # Already resolved: nothing more to do.
    assert {:ok, nil} = Failure.resolve(grain, now: @t2)
  end

  test "a malformed grain or a missing producer or gap writes nothing", %{grain: grain, org: org} do
    assert {:error, {:invalid_grain, :organization_id}} =
             open(%{grain | organization_id: "not-a-uuid"}, @t1)

    assert {:error, {:invalid_grain, :subject_id}} = open(%{grain | subject_id: " "}, @t1)
    assert {:error, {:invalid_grain, :control_id}} = open(Map.delete(grain, :control_id), @t1)
    assert {:error, {:invalid_grain, :not_a_map}} = Failure.resolve(:nope)
    assert {:error, {:missing, :producer}} = open(grain, @t1, producer: "")
    assert {:error, {:missing, :gap}} = open(grain, @t1, gap: nil)

    assert {:ok, []} = AshCompliance.Domain.findings_for_organization(org, authorize?: false)
  end
end
