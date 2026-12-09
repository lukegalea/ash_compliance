<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# Ownership and freshness

A control file says who owns each SOC 2 criterion and how it is evidenced.
This package checks that file against the full criteria catalogue and keeps
asking whether the evidence is still current. Software here never claims
compliance. Its outputs are *owned*, *evidenced* or *unknown*.

## The catalogue

`AshCompliance.Ownership.Criteria` lists all 61 Trust Services Criteria
(2017) by id and category, each with a short title written for this package.
It is data, and a host cannot remove an entry. A host chooses which
*categories* are in its audit.

| Category | Ids | Count |
|---|---|---|
| `:security` | CC1.1 to CC9.2 | 33 |
| `:availability` | A1.1 to A1.3 | 3 |
| `:processing_integrity` | PI1.1 to PI1.5 | 5 |
| `:confidentiality` | C1.1 to C1.2 | 2 |
| `:privacy` | P1.1 to P8.1 | 18 |

## The control file

Ownership rows go under a top-level `"criteria"` key, beside whatever the file
already holds (`"frameworks"`, `"controls"`, `"$comment"`). A file without the
key stays valid; the checker reports each criterion as missing.

```json
{
  "criteria": [
    {
      "id": "CC6.1",
      "class": "PLATFORM-EVIDENCED",
      "applicability": "applicable",
      "frequency": "daily",
      "owner_role": "Head of Engineering",
      "evidence_producer": "module:MyApp.Evidence.AccessSnapshot",
      "operating_process": "file:docs/runbooks/access-review.md",
      "test_ref": "file:test/my_app/access_test.exs"
    }
  ]
}
```

| Field | Meaning |
|---|---|
| `class` | `PLATFORM-ENFORCED`, `PLATFORM-EVIDENCED`, `HOST-APP`, `INFRA`, `VENDOR` or `ORG` |
| `applicability` | `applicable`, or `not_applicable` with a `rationale` |
| `frequency` | `continuous`, `daily`, `weekly`, `monthly`, `quarterly`, `semiannual` or `annual` |
| `owner_role` | the accountable role |
| `evidence_producer` | the code or system that collects evidence: `module:`, `mix:` or `file:` |
| `operating_process` | the process people follow, same reference forms |
| `test_ref` | the test or check that proves the control, same reference forms |
| `vendor_ref` | for `VENDOR` rows, the vendor report relied on |
| `complementary_controls` | for `VENDOR` rows, the criteria in this file that cover what the vendor leaves to you |

A row never carries `status`. Status is derived from evidence every time it is
asked, so a stored one would be a claim nothing keeps true. The checker
rejects the key.

## `mix ash_compliance.controls.check`

```
mix ash_compliance.controls.check
mix ash_compliance.controls.check --file docs/controls.json --categories security,availability
mix ash_compliance.controls.check --require-producer-proof
mix ash_compliance.controls.check --report
```

Fails, naming each row, on a missing criterion, no owner role, an
unresolvable producer or process, no `test_ref`, a `PLATFORM-*` row whose test
or producer does not resolve, a recurring `ORG` or `HOST-APP` row with no
process, and a `VENDOR` row with no complementary controls. `--report` lists
every problem and exits 0 so a host can adopt the check before the file is
finished. A clean run says the file is complete, not that anything operates.

### Turning on producer proof

By default a producer passes when its module, Mix task or file exists. That
proves the name resolves, not that anything records evidence, so a file can
reach zero problems with no producer wired. A host turns the stronger check on
with `--require-producer-proof` (or `require_producer_proof: true` to
`Check.run/2`). Each `module:` or `mix:` producer must then export
`evidence_controls/0`, returning the criterion ids it records artifacts for:

```elixir
def evidence_controls, do: ["CC6.1", "CC6.3"]
```

A `file:` producer can never declare this and is reported as
`:unproven_producer`. Declare it in the same change that makes the producer
call the evidence writer, and run the flag in CI. Rows whose producers have
not been wired yet are the gap list.

## Evidence

`AshCompliance.Ownership.Evidence.record/4` writes an `EvidenceArtifact`: dated,
with the SHA-256 of the content, naming its producer. The producer name is the
same reference the control row carries. `EvidenceArtifact` has no update or
destroy action; a correction is a new artifact. `collect/4` runs a producer
function and records what it returns. A producer that errors, raises or
returns nothing leaves no artifact, so the control reads as missing or stale.

## Evidence producers and the runner

Most evidence comes from automated checks: a cloud scanner's report, an
endpoint agent's results log, a forge's repository settings. Each such source
is an `AshCompliance.Evidence.Producer`, and `AshCompliance.Evidence.Runner`
turns what it saw into evidence.

```elixir
defmodule MyApp.Evidence.CloudScanner do
  @behaviour AshCompliance.Evidence.Producer

  @impl true
  def producer, do: "module:" <> inspect(__MODULE__)

  @impl true
  def evidence_controls, do: ["CC6.6", "A1.2"]

  @impl true
  def scope?(scope, _config), do: String.starts_with?(scope, "aws:")

  @impl true
  def collect(config) do
    # Read config[:report]; return one result per account.
    {:ok,
     [
       %{
         scope: "aws:111122223333",
         collected_at: ~U[2026-12-03 05:00:00Z],
         checks: [
           %{id: "vpc_flow_logs", status: :pass, criteria: ["CC6.6"]},
           %{id: "s3_versioning", status: :fail, criteria: ["A1.2"]}
         ]
       }
     ]}
  end
end

AshCompliance.Evidence.Runner.run(MyApp.Evidence.CloudScanner, organization_id,
  config: [report: "/var/lib/scanner/latest.json"],
  production_scopes: ["aws:111122223333"]
)
```

For each scope and each declared criterion its checks name, the runner records
one artifact (a JSON summary of the checks, method `:test`, subject
`{"evidence_scope", scope}`, collected at the source's own observation time).
Then:

| What the producer returned | What the runner writes | How the criterion reads |
|---|---|---|
| A production scope whose checks for a criterion all pass | the artifact, then resolves any open finding for it | `:evidenced` |
| A failed check whose declared compensation holds | the artifact, with that check recorded `:compensated`; no finding, and it resolves any open one | `:compensated` |
| A production scope with a failed check, or a compensation that no longer holds | a `:noncompliant` finding (`evidence_producer_check_failed`), then the artifact | `:unknown`, `:open_failure` |
| No result for a declared production scope the producer owns | a finding per declared criterion (`evidence_producer_scope_missing`) | `:unknown`, `:open_failure` |
| A scope not declared production, or one the producer disowns | the artifact, `:non_production`; no finding | `:unknown`, `:non_production` |
| A check that is neither `:pass` nor `:fail`, or a criterion it does not declare | nothing | `:unknown` unless other evidence counts |
| An error, a raise, a malformed result | nothing; `{:error, {:producer_failed, reason}}` | stale, then `:unknown` |

A failed check may declare what offsets it instead of being a bare failure:

```elixir
%{
  id: "review_required",
  status: :fail,
  criteria: ["CC8.1"],
  compensation: %{
    reason: "One maintainer: no second approver can exist, so CI and branch rules carry it",
    checks: ["status_checks_required", "force_push_blocked", "deletion_blocked"],
    review_by: ~D[2027-03-04]
  }
}
```

The runner evaluates the declaration, not the producer: the check is recorded
`:compensated` only while every named check is exactly one `:pass` in the same
result (a failed, skipped, missing or itself-compensated check does not hold)
and `review_by` has not passed. A producer never returns `:compensated`; it
reports the failure and the declaration. A compensated criterion is never
`:evidenced` and never claims compliance. When the review date passes, or a
later run's checks no longer hold, the check is a failure again and the usual
finding is opened.

A run opens every finding before it records any artifact, and resolves earlier
findings only after its artifacts are written. A write that fails stops the
run, so a criterion is never left evidenced by checks that failed. A finding
for a missing scope is resolved when the scope reports again: by its checks for
the criteria they name, and by having reported at all for the rest.

A producer that does not fit this shape files its own failures with
`AshCompliance.Evidence.Failure`: `open/2` sets the finding at a grain to
`:noncompliant` naming the producer (keeping its first-seen time), and
`resolve/2` closes it when a later check passes, optionally only when it names
a given producer or gap.

## The evidence archive and retention

Evidence piles up: a daily producer writes 365 artifacts a year for each
criterion it evidences. The package moves old artifacts out of the hot table
into an archive the host builds on its own resource, so the host's domain,
policies and table name apply:

```elixir
defmodule MyApp.Compliance.ArchivedEvidence do
  use Ash.Resource,
    domain: MyApp.Compliance,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  use AshCompliance.Resources,
      {:evidence_archive, table: "evidence_artifact_archive", repo: MyApp.Repo}

  policies do
    # who may read archived evidence
  end
end
```

```elixir
config :ash_compliance, evidence_archive: MyApp.Compliance.ArchivedEvidence
```

Generate the table with `mix ash.codegen`. The archive has the hot table's
columns plus `archived_at`, no create, update or destroy action, and a guard
trigger that refuses every update and any delete of an artifact collected less
than 400 days ago. `:guard_function` names the trigger's function, for a host
that already has one.

`AshCompliance.Ownership.Retention.archive/1` moves one batch of artifacts
older than `:hot_days` (default and floor 90). In one transaction it copies
them, checks the copy (the same count, every column equal, the same SHA-256
over the hashes, every stored `content` hashing to its `hash`) and only then
deletes the hot rows. A failed check rolls everything back and returns
`{:failed, run}` with the reason. **The newest artifact of each organization,
control and collector stays hot whatever its age**, so an annual control's
single artifact is never moved for being a hundred days old.

`purge/1` deletes archived artifacts older than `:purge_after_days`, which is
`nil` (never) unless given and refused under 400. Call both from your own
scheduled job, with your own configuration and actor; pass `:archive_run` (a
resource with a `:record` create action, such as an `ash_events_chain` run
ledger) to record each step.

Every read of evidence takes the hot table and the archive together:
`AshCompliance.Ownership.Evidence.for_control/3` returns both, each artifact
once and oldest first, and the freshness sweep reads through it. Moving an
artifact never changes what a sweep finds.

## Freshness

`AshCompliance.Ownership.Freshness` is a pure evaluator. For each in-scope
criterion it returns one of:

| State | When |
|---|---|
| `:evidenced` | every source the row declares (producer, process, vendor reference) has a well-formed artifact inside the frequency window |
| `:compensated` | the evidence is current, but a failed check is offset by a declared compensation that still holds; a failure is offset, not shown to operate |
| `:owned` | a `PLATFORM-ENFORCED` row with no evidence source |
| `:not_applicable` | declared so, with a rationale |
| `:unknown` | everything else |

`:unknown` covers: control file missing or malformed, no row, an unknown class
or frequency, no owner, no artifact, a stale artifact, a future-dated one, a
malformed timestamp or hash, and an artifact from a producer the row does not
name. A process that did not run inside its window is an overdue source, and
shows the same way. A compensation whose `review_by` date has passed, or whose
named checks are not all passes in the recorded run, is `:unknown` again, never
`:evidenced`; an unknown check never compensates.

## The worker

`AshCompliance.Workers.EvidenceFreshness` runs
`AshCompliance.Ownership.Sweep` on a schedule you choose. Each `:unknown`
criterion raises a `Finding` with status `:unknown` under the subject
`evidence_freshness`. When the evidence is established again the finding is
resolved and its status stays `:unknown`; fresh evidence shows an owner and
recent artifacts, not compliance. The worker reports and never blocks: it
succeeds whatever it finds, and fails only when the sweep could not run.

These findings are written to the projection resource directly, not through the
event log, so a projector rebuild does not reproduce them; the next sweep does.

### Silencing

The only way to silence a criterion is a `PolicyOverride` waiver for rule id
`evidence-freshness:<criterion>` (`Freshness.rule_id/1`) with a named approver
an expiry no more than 90 days after its start, and a recorded requester who
is a different person from the approver (`PolicyOverride.requested_by`, checked
by the same separation-of-duties decision the operator processes use; the
create is refused otherwise). While it is in force no finding is raised and the result
carries `silenced_by`; the criterion is still `:unknown`. At the expiry it
stops silencing and the next sweep raises the finding again. An override with
no approver, no expiry, a longer window, or no distinct requester never silences.
