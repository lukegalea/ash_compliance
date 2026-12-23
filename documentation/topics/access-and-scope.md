<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# Access, scope and authors

## Policies and authorization (host-owned)

Who may look at compliance, and which actor may waive which control, are
decisions for the host, made in front of these resources: their modules are the
package's, so a host cannot add a policy to them. Each carries one read policy,
which scopes a read to the actor's organization when the host says which that is
(see [Read scope](#read-scope)), and one write policy, which does the same for
writes (see [Write scope](#write-scope)). Both are open until they are configured,
except for writes to two resources. `ApprovalAttempt` and `PolicyOverride`, whose rows stand as an approval on
record and name an approver the caller supplies, refuse every write from an
actor. A host writes them from its own authorized action
with `authorize?: false`, or through `Processes.Approval` and
`Processes.Gate`, which do. The seam is the `actor:`/`authorize?:` options every
domain interface, `AshCompliance.Oscal` function and
`AshCompliance.Testing.drain_sync/3` call accepts. Inside the package,
`authorize?: false` appears only in **trusted machinery** — the compiler
gather, the projector's evaluation write, the `set_active_bundle` check, and
the mix tasks — each with a justification comment at the site; none of them
carry a user request. If your policies must fire on those paths, that is a
design conversation, not a config flag.

## Tenancy (by explicit organization, by design)

These resources do **not** use Ash multitenancy (`strategy :attribute`).
Tenancy is carried by explicit `organization_id` attributes and per-
organization read actions (`active_rule_set_revisions`, `valid_policy_overrides`,
`findings_for_organization`, …), and on the data plane by the finding grain
`[organization_id, control_id, subject_type, subject_id]` itself. That is a
deliberate design: compliance rows must be queryable and referential across
tenants (shared catalogs with `organization_id: nil`, control mappings,
evidence), and schema-per-tenant style partitioning would fracture exactly
the joins the control plane exists for. Tenant isolation is asserted by the
compiler (an override for tenant A never reaches tenant B's compile) and by
the grain, not by a query filter bolted on at each call site.

## Read scope

A host that shows these rows to its tenants' people names a module that answers
which organization an actor reads in:

```elixir
config :ash_compliance, read_scope: MyApp.ComplianceReadScope
```

Every authorized read of every resource is then filtered to that organization's
rows and the shared ones (`organization_id: nil`), whichever action, page or
tool made it. Without the setting, the plain `:read` returns every
organization's rows.

`AshCompliance.ReadScope` lists what the setting covers and what it does not. It
needs a SAT solver in the host (`:picosat_elixir` or `:simple_sat`).

## Write scope

The same module can say which organization an actor writes in:

```elixir
config :ash_compliance,
  read_scope: MyApp.ComplianceScope,
  write_scope: MyApp.ComplianceScope
```

Every authorized write of every resource is then held to that organization. A new
row gets it when the caller leaves `organization_id` out, and a write that names
another is refused. An update of another organization's row, or a reference to
one, reads as not found, the same as an id no row has. Shared rows
(`organization_id: nil`) can be read and pointed to, and only an actor the module
answers `:every` for can create or change one. A caller with no organization
writes nothing. `AshCompliance.WriteScope` has the whole list.

Without the setting, writes are the host's to guard: it checks the organization
before each one, and a row written with no organization is shared with everyone.

Seeds, jobs and other code with no person behind it pass `authorize?: false`, or
an actor the module answers `:every` for. Give them one or the other before
turning the setting on: a write that names no actor is refused.

## Authors

A host can have every rule set put into force by somebody who did not write it. It
names a module that answers who an actor is:

```elixir
config :ash_compliance, authorship: MyApp.ComplianceAuthorship
```

A `RuleSetRevision` then records its authors when it is drafted, and `activate`
is refused to each of them, whatever `authorize?:` says. The authors are whoever
drafted it, and those of the draft it was made from. A revision with no author on
record can be put into force only by the host's own machinery, so a person drafts
a copy of it first. Seeds and jobs name an actor the module answers `:system` for.
`AshCompliance.Authorship` has the rest, and what it cannot see.

Without the setting nothing is recorded, and anybody who may write a revision may
activate it.
