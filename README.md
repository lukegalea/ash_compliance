<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# AshCompliance

<!-- package-card:overview:start -->

Keeps compliance findings current from your events: control catalogs and rules compiled into versioned bundles, with an append-only record of every evaluation.

- **Status:** early. 0.x and git only. The test suite runs against real PostgreSQL.
- **On the [spectrum](https://github.com/lukegalea/ash_enterprise/blob/main/docs/manifesto/08-models-observe-declarations-decide.md#the-spectrum):** a rule, a decision table or a constraint. Rules decide from admitted facts. Missing evidence is unknown, never compliant.
- **Where it fits:** [the domain map](https://github.com/lukegalea/ash_enterprise/blob/main/docs/DOMAIN-MAP.md).

<!-- package-card:overview:end -->

## The idea in thirty seconds

Declare a rule set with `ash_rules` (its DSL, its verifiers), register it as
a revision, compile the tenant's bundle, and let the projector keep the
findings current:

```elixir
# One-time setup per tenant (see documentation/topics/layering-and-combining.md).
# Everything below goes through the AshCompliance.Domain code interfaces.
revision =
  AshCompliance.Domain.draft_rule_set_revision!(%{
    organization_id: org_id,
    name: "kyc-baseline",
    layer: :global_mandatory,
    rules_json: AshRules.Ir.encode!(MyApp.Compliance.Rules.__bundle__()),
    content_hash: MyApp.Compliance.Rules.__bundle__().content_hash
  })

revision
|> AshCompliance.Domain.validate_rule_set_revision!()
|> AshCompliance.Domain.approve_rule_set_revision!()
|> AshCompliance.Domain.activate_rule_set_revision!()

{:ok, bundle} =
  AshCompliance.Domain.compile_policy_bundle(%{organization_id: org_id})

AshCompliance.Domain.activate_policy_bundle!(bundle)
```

Then a projector keeps the findings current from your domain events: see
[declaring a projector](documentation/topics/the-projector.md#declaring-a-projector).

## Why two records

A finding answers "is this subject compliant now". An evaluation answers "what did the engine decide, on
which facts, under which bundle". The first is projected and updated. The second is only appended. A rule
set is compiled into a bundle with a content hash, and every finding and evaluation names that hash.
Missing evidence is `unknown`, never `compliant`.

## Installation

Not yet on Hex. As a git dependency:

```elixir
defp deps do
  [
    {:ash_compliance, github: "lukegalea/ash_compliance"}
  ]
end
```

- **PostgreSQL 18** with the `btree_gist` extension. Six control-plane resources are temporal. Set
  `min_pg_version` to 18 and add `btree_gist` to `installed_extensions` in your repo.
- Elixir 1.20 or later. Ash 3.39 or later (`ash_events_projections` requires it) and `ash_postgres ~> 2.14`.
- The resources carry policies, so your application needs a SAT solver such as `simple_sat`.
- `ash_compliance` pins `ash_operations` to a commit. If your project also names `ash_operations`, add
  `override: true`.
- Set the repo in `config/config.exs`, before dependencies compile. The resources bind it at compile time.
  Without it they bind to a test-only module.

```elixir
# config/config.exs
config :ash_compliance, repo: MyApp.Repo

config :ash_events_projections,
  repo: MyApp.Repo,
  pubsub: MyApp.PubSub,
  event_log: MyApp.Events.Event,
  projectors: [MyApp.ComplianceProjector]
```

Include `AshCompliance.Domain` in your Ash domains, add `AshEvents.Projections.Supervisor` to your
supervision tree, and generate migrations for the `ash_compliance_*` tables (the test suite's
`priv/test_repo/migrations` doubles as a reference schema).

Read [access, scope and authors](documentation/topics/access-and-scope.md) before people use it. Reads and
writes are open across organizations until you configure them.

## Works with

<!-- package-card:works-with:start -->

| With | You get | How it arrives | Where they join |
|---|---|---|---|
| `ash_rules` | The rules themselves: bundles in, outcomes out. | required dependency | [code](lib/ash_compliance/compiler.ex) |
| `ash_events_projections` | Findings kept current from your event log, with checkpoints. | required dependency | [code](lib/ash_compliance/projector.ex) |
| `ash_operations` | Evidence collected from GitHub branch protection settings. | required dependency | [code](lib/ash_compliance/evidence/producers/github_branch_protection.ex) |
| `ash_bpmn` | The shipped operator process templates run as processes. | optional dependency | [code](lib/ash_compliance/processes/templates.ex) |
| `ash_decisions` | Separation of duties and triage routing decided by the shipped DMN tables. | optional dependency | [code](lib/ash_compliance/processes/separation_of_duties.ex) |
| `ash_judgments` | A recorded judgment becomes an evidence artifact. | joined by the host, or by the other package | [code](lib/ash_compliance/resources/evidence_artifact.ex) |

<!-- package-card:works-with:end -->

## What it adds

<!-- package-card:surfaces:start -->

| Surface | Kind |
|---|---|
| [`AshCompliance.Domain`](lib/ash_compliance/domain.ex) | resources and code interfaces for catalogs, rule sets, bundles and findings |
| [`AshCompliance.Compiler`, `Layering`](lib/ash_compliance/compiler.ex) | rule sets and profiles compiled into one bundle |
| [`use AshCompliance.Projector`](lib/ash_compliance/projector.ex) | findings and evaluations from events |
| [`AshCompliance.Evidence.Producer`, `FactBuilder`](lib/ash_compliance/evidence/producer.ex) | behaviours the host implements |
| [`use AshCompliance.Web.RulesetEditorLive`](lib/ash_compliance/web/ruleset_editor_live.ex) | LiveView: edit a rule set |
| [`mix ash_compliance.import_oscal`, `export_oscal`](lib/ash_compliance/oscal.ex) | mix tasks: OSCAL catalogs and profiles |

<!-- package-card:surfaces:end -->

## See it working

<!-- package-card:journeys:start -->

- [See why a control is breached](https://github.com/lukegalea/ash_enterprise/blob/main/docs/journeys/en/see_why_a_control_is_breached.md)

![Findings in ash_enterprise: each row has a control, a status, a subject, a severity and a reason; unknown rows name the missing fact and sit above noncompliant and compliant rows](documentation/assets/findings.png)

![The evaluation log in ash_enterprise: each row has a control, an outcome, the bundle's content hash, the missing facts, the source event and the time](documentation/assets/evaluation-audit-trail.png)

A worked example that CI runs: [`test/projector_drain_test.exs`](test/projector_drain_test.exs).

<!-- package-card:journeys:end -->

## What it does not do

<!-- package-card:limits:start -->

- There is no wire API. Exposing findings over HTTP is the host's code.
- It needs PostgreSQL 18.
- Reads and writes are not held to an organization until the host configures a read scope and a write scope.
- The host adds Oban to run the freshness and overdue workers.
- The host adds `ash_bpmn` and `ash_decisions` to run the process templates. Without the decision engine an approval is refused. `ash_decisions` requires `ash_induction`, which is source-available, not open source.
- Its OSCAL assessment results never say `satisfied`.

<!-- package-card:limits:end -->

## Guides

- [What ships](documentation/topics/what-ships.md): every part, with screenshots.
- [How it works](documentation/topics/how-it-works.md): the two planes, the bundle lifecycle, the projector flow.
- [Access, scope and authors](documentation/topics/access-and-scope.md): policies, tenancy, read and write scope.
- [Layering and combining](documentation/topics/layering-and-combining.md): schemes and what each layer may do.
- [The projector](documentation/topics/the-projector.md): grain, facts, translation, replay.
- [OSCAL](documentation/topics/oscal.md): catalog and profile import and export, assessment results.
- [Ownership and freshness](documentation/topics/ownership-and-freshness.md): criteria, control files, evidence.
- [The boundary declaration](documentation/topics/boundary.md): production environments and the controls that read them.
- [Operator processes and access reviews](documentation/topics/operator-processes.md): BPMN and DMN templates.
- [What it refuses](documentation/topics/what-it-refuses.md): the refusals, verbatim.

## Development

The devenv Postgres listens on **5435**; tests default to it:

```bash
PGPORT=5435 mix test          # config/test.exs documents DB_HOST/DB_USER/DB_PASSWORD overrides
```

## Contributing

Issues and PRs at [github.com/lukegalea/ash_compliance](https://github.com/lukegalea/ash_compliance).
`mix compile --warnings-as-errors`, `mix test`, `mix format --check-formatted`
and `mix credo --strict` must pass; CI runs all four.

Run `bin/install-hooks` once per clone. Git then runs `.githooks/pre-push` before every push: it
runs `scripts/pre-ci --only push`, the static checks CI runs (compile with warnings as errors,
format, Credo and the Iron Laws judge). CI runs each static job from the same script, so the hook
and CI check the same list.

Agents: read [AGENTS.md](AGENTS.md) before you change this repository. It links the agent constitution (`AGENT_PRINCIPLES.md`).

## Licence

MIT. The NIST OSCAL schemas vendored in `priv/oscal/` are CC0-1.0.
