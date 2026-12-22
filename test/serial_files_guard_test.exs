# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.SerialFilesGuardTest do
  @moduledoc """
  Stops new serial tests and node-global writes in async tests. A test file that is not
  `async: true` runs alone. The files serial today are the seed list below; it only shrinks. A new
  serial file must say, in a comment within 4 lines above `async: false`, which global resource
  forces it. The checks are `ScopedEnv.Guard`'s. Plain file reads, no database.
  """

  use ExUnit.Case, async: true

  @this_file "test/serial_files_guard_test.exs"

  # Serial test files today. Make one async, then delete its line.
  @serial_seed ~w(
    test/access_review_test.exs
    test/activate_succession_test.exs
    test/approval_records_authorization_test.exs
    test/evidence/github_branch_protection_test.exs
    test/evidence_archive_test.exs
    test/evidence_failure_test.exs
    test/evidence_runner_test.exs
    test/oscal_assessment_results_test.exs
    test/oscal_tasks_test.exs
    test/ownership_evidence_content_test.exs
    test/ownership_package_test.exs
    test/ownership_sweep_test.exs
    test/ownership_task_test.exs
    test/processes_approval_test.exs
    test/processes_completion_test.exs
    test/processes_overdue_test.exs
    test/processes_support_test.exs
    test/projector_drain_test.exs
    test/rule_names_atoms_test.exs
    test/rule_set_diff_test.exs
    test/rule_set_trial_test.exs
    test/ruleset_editor_atom_safety_test.exs
    test/temporal_catalog_version_test.exs
    test/temporal_control_revision_test.exs
    test/temporal_profile_revision_test.exs
    test/temporal_rule_set_revision_test.exs
    test/temporal_tenant_policy_set_test.exs
    test/temporal_waiver_test.exs
    test/waiver_chain_test.exs
    test/write_scope_test.exs
  )

  defp async?(path), do: path |> File.read!() |> ScopedEnv.Guard.async?()

  defp test_files do
    for path <- Path.wildcard("test/**/*_test.exs"), path != @this_file, do: path
  end

  defp serial_files, do: Enum.reject(test_files(), &async?/1)

  test "a serial test file is on the seed list or names the global resource that forces it" do
    undocumented =
      serial_files()
      |> ScopedEnv.Guard.undocumented_serial()
      |> Enum.map(&(&1 |> String.split(":", parts: 2) |> hd()))

    offences =
      for path <- serial_files(),
          path not in @serial_seed,
          not (File.read!(path) =~ "async: false" and path not in undocumented) do
        "#{path}: not `async: true`. Make it async, or write `async: false` with a comment " <>
          "within 4 lines above it naming the global resource"
      end

    assert offences == []
  end

  test "every serial seed entry is still a serial test file, so the list only shrinks" do
    offences =
      for path <- @serial_seed,
          reason = stale(path),
          do: "#{path}: #{reason}; delete it from the seed list"

    assert offences == []
  end

  test "an async test file writes no node-global state" do
    assert ScopedEnv.Guard.global_writes(test_files()) == []
  end

  defp stale(path) do
    cond do
      not File.exists?(path) -> "gone"
      async?(path) -> "now async"
      true -> nil
    end
  end
end
