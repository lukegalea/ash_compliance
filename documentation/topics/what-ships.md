<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# What ships

* **Control plane** — `Catalog`/`CatalogVersion`, `Control`/`ControlRevision`,
  `Profile`/`ProfileRevision` (tailoring operations stored as data),
  `RuleSetRevision` (draft → validated → approved → active → retired/revoked),
  `TenantPolicySet`, `PolicyOverride` (waivers with bounded time, approver and
  compensating controls), `ControlMapping`, and the immutable
  `PolicyBundle` with compile and validate-before-activate actions.
* **The layering compiler** — `AshCompliance.Compiler.compile/1` over a
  declared `AshCompliance.Layering` scheme (six ranks by default), a pure
  `resolve/3` for scoped "what applies here" reads, explicit combining, and
  waiver expiry evaluated against the compile clock.
* **The projector** — `AshCompliance.Projector`, a macro over
  `ash_events_projections` providing the evaluator-to-ops translation; the
  host declares the grain. `Finding` is a ProjectionResource on the
  `[organization_id, control_id, subject_type, subject_id]` grain.
* **The auditor's truth** — `ComplianceEvaluation` (append-only) and
  `EvidenceArtifact` (immutable, hash + media type + collector + method +
  chain of custody + retention class), and an evidence archive the host builds
  with `use AshCompliance.Resources, {:evidence_archive, opts}`: old artifacts
  move there by a verified copy (`AshCompliance.Ownership.Retention`), and
  every read of evidence takes the hot table and the archive together.
* **Evidence producers** — the `AshCompliance.Evidence.Producer` behaviour
  for automated checks (scanners, endpoint agents, settings reads) and
  `AshCompliance.Evidence.Runner`, which records their results per criterion
  and scope, counts only declared production scopes, keeps a failed check or a
  production scope that stopped reporting open as a finding until a clean run
  resolves it, and records a failed check a producer declares a compensation
  for as `compensated` (never `evidenced`) while every check it rests on holds
  and its review date has not passed.
* **OSCAL interop** — catalog and profile import/export via
  `AshCompliance.Oscal` and the `mix ash_compliance.import_oscal` /
  `mix ash_compliance.export_oscal` tasks, and assessment results for an
  auditor (`AshCompliance.Ownership.Package.sections/4`,
  `AshCompliance.Oscal.AssessmentResults.build/2`), checked by
  `AssessmentResults.validate/1` against NIST's OSCAL 1.2.3 schema, which ships
  in `priv/oscal/` (validation needs the optional `jsv` dependency). They never
  say `satisfied`.
* **Rule set diffs** — `AshCompliance.RuleSet.Diff.diff/2` says what changed
  between two `RuleSetRevision`s, over the bundles they pin rather than the
  JSON text: the layer and combining algorithm, each rule by id and each fact
  by name, as plain change maps a host can render or store.
* **Rule set trials** — `AshCompliance.RuleSet.Trial.run/3` answers recorded
  evaluations again under a bundle compiled as if a draft `RuleSetRevision`
  were active (`AshCompliance.Compiler.compile/1` with `:candidate`), and says
  for each control whose answer would change and which way. One whose recorded
  answer does not come out again is `:unreproducible`, never `:unchanged`.
* **Record-level status** — `AshCompliance.status_for/2` evaluates the
  active bundle against one record, read-only, and returns per-rule verdicts
  (`AshCompliance.Status`, `AshCompliance.Status.Verdict`). The host supplies
  facts through the `AshCompliance.FactBuilder` behaviour.
  `AshCompliance.status_questions/2` lists the absences a person must answer
  before an `:unknown` rule can decide.

There is deliberately **no wire API**: exposing these over HTTP is the host's
concern. The package does ship one LiveView, a ruleset editor
(`AshCompliance.Web.RulesetEditorLive`, a `use` macro). Every public action
is nonetheless exposed as a **code interface on `AshCompliance.Domain`**
(`record_evaluation/2`, `get_finding_by_id/2`, `active_policy_bundle/2`, the
bundle compile/activate/retire lifecycle, the OSCAL-facing reads, …) — hosts
and this package's own internals call those, never raw `Ash.create!` /
`Ash.Query` pipelines.

## On screen

The screenshots are the reference integration — customer KYC compliance in
`ash_enterprise` — running live, unmodified:

![The findings surface: controls, subjects, breach counts and the rule's own explanation, with unknowns leading](../assets/findings.png)

The status column is the outcome lattice on display. *Unknown* rows lead
because they are the interesting ones: sanctions screening has not cleared,
so the subject cannot be called compliant — and the "Why" column says
exactly which fact is missing.

![The evaluation log: one append-only row per decision, pinning the bundle hash, the missing facts and the source event](../assets/evaluation-audit-trail.png)

Every evaluation pins the content hash of the bundle that produced it. An
auditor reconstructs any past decision from this table alone — no code path
rewrites it.

![Rule set revisions across the layering precedence, each with its lifecycle status](../assets/rule-set-layers.png)

Layers are a property of the revision: the non-waivable floor, the mandatory
baseline (twice — revision 2 sits below as a draft, awaiting reviewed
activation), the tenant's strengthening set.

![The subject-facing view: projected users carrying their compliance status and open gap count as ordinary calculations](../assets/subject-compliance.png)

Findings project back onto the subject as plain calculations (`kyc_status`,
`compliant?`, `gap_count`) — no rules engine in the query path. The same
screen shows where each subject came from: the legacy estate's own rows,
projected through the strangler ledger.
