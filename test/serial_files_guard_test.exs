# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshCompliance.SerialFilesGuardTest do
  # The checks are ScopedEnv.Guard.Case's (plain file reads, no database). Every list only
  # shrinks: make a file async, or move its write to ScopedEnv.Test, then delete its line.
  use ScopedEnv.Guard.Case,
    # Serial test files when the guard went in.
    serial_seed: ~w(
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
end
