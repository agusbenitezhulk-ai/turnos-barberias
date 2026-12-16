# Multi-professional rollback and recovery runbook

Status: planning document only. No rollback SQL is authorized or included.
Production has not received the multi-professional schema or RPC changes.

## Non-negotiable safety rules

- Do not run this procedure against production until the release has a tested
  backup/restore plan, a disposable PostgreSQL rehearsal, and explicit owner approval.
- Never delete or rewrite existing bookings to make a migration pass.
- Never drop the legacy unique index before every booking writer is compatible,
  the replacement index is valid, and concurrency tests have passed.
- A rollback of the application does not require a destructive database rollback.
  Prefer leaving additive schema/RPC objects inert while restoring the prior
  frontend and RPC behavior.
- Do not use `DROP TABLE ... CASCADE`, truncate bookings, or drop
  `bookings.barber_id` as an emergency rollback.

## Release checkpoints and abort conditions

### Checkpoint 0 — before any schema change

1. Take a Supabase backup/snapshot using the platform's supported recovery path.
2. Record the current schema/index definitions, RPC definitions and ACLs.
3. Export a booking reconciliation snapshot containing booking ID, shop ID,
   date, slot, cancellation state, client/service references and token. Store it
   securely; never publish tokens in CI logs or repository artifacts.
4. Verify the backup can be restored to an isolated project.
5. Run the read-only preflight and retain the result.

Abort if a restorable backup is unavailable, the snapshot cannot be reconciled,
or the exact deployed frontend/RPC versions cannot be identified.

### Checkpoint 1 — additive schema (Phase 1)

- Apply only in a disposable project first.
- Phase 1 creates professionals, weekly hours, blocks and nullable
  `bookings.barber_id`, then assigns existing bookings to an initial professional.
- Reconcile booking counts and immutable booking fields before/after. Expected:
  same booking count; same IDs, shop, date, slot, client, phone, service,
  cancellation state and token; only the new `barber_id` assignment is added.
- Keep the legacy unique index unchanged.

Abort on any count mismatch, null assignment after backfill, cross-shop
assignment, duplicate active starts, or unexpected change to a booking field.
Do not attempt a destructive down migration. Leave the additive schema inert
and restore the previous application/RPC behavior.

### Checkpoint 2 — RPC and frontend compatibility (Phases 2–4)

- Apply and test in development only, in documented order.
- Test old clients against legacy-compatible RPCs and new clients against
  professional-aware RPCs.
- Test owner permissions, cross-shop IDs, invalid inputs, cancellations,
  recovery tokens and one-time ratings.
- Do not switch production frontend to the new RPCs until those RPCs exist in
  the target database and the end-to-end test suite passes.

Abort if any legacy flow breaks, if a writer omits `barber_id`, or if
availability and insert operations do not share the professional row lock.

Rollback action: restore the previously deployed frontend and legacy RPC
definitions from the recorded release. Keep additive tables/column and the
legacy index in place; this is safer than dropping data-bearing structures.
Do not remove any new RPC until callers have been routed away and grants have
been reviewed.

### Checkpoint 3 — index cutover (separate, high-risk operation)

The legacy global unique index currently prevents two professionals in one
shop from booking the same start time. The target index is unique on
`(shop_id, barber_id, day, slot) WHERE NOT cancelled`.

Preconditions:
- all booking-writing RPCs, jobs, triggers, integrations and admin tools have
  been inventoried and upgraded;
- every booking has a valid professional belonging to the same shop;
- zero duplicate active starts exist per professional;
- the new index has been built and verified valid while the legacy index is
  still present;
- all functional, integration and concurrent booking tests pass.

The new index should be created concurrently and verified in
`pg_index.indisvalid` before the old global index is removed. This index
operation is not a generic transactional migration; rehearse exact DDL and
failure recovery in the same PostgreSQL version first. The actual production
cutover must be a separately reviewed script and maintenance window.

Abort before dropping the old index if the new index build fails or is invalid.
The old index remains the protection against same-slot cross-professional
duplicates.

### Rollback after index cutover

A simple index swap-back is not guaranteed to work. Once parallel bookings have
been accepted, different professionals may have active bookings at the same
shop/date/slot. Recreating the old global unique index will fail while such
pairs exist.

Safe rollback sequence:
1. Put booking creation into maintenance mode / disable all public and manual
   booking writers using a previously tested operational switch.
2. Keep cancellation and read-only owner/customer views available if safe.
3. Identify all active same-shop/date/slot collisions across professionals.
4. Do not cancel, merge, move or delete appointments automatically. Have the
   barber shop contact affected customers and resolve each collision explicitly.
5. Verify no collisions remain and all writers are paused.
6. Recreate and validate the legacy global unique index.
7. Restore the previous frontend and legacy RPC definitions.
8. Re-enable booking writers only after the legacy index is valid and a smoke
   test confirms the old booking path works.
9. Preserve the professional assignment data and additive tables for diagnosis;
   remove them only in a separately approved future cleanup after backups and
   retention requirements are satisfied.

If collisions cannot be resolved safely, do not force the legacy index back.
Keep bookings paused and escalate for manual recovery; preserving customer
appointments takes priority over restoring write availability quickly.

## Recovery verification

After any rollback or restore:
- compare booking counts and stable booking fields to the pre-release snapshot;
- verify every active booking remains visible in the owner panel;
- verify cancellation state and customer tokens are unchanged;
- verify no active duplicate exists under the currently enforced index;
- test one new booking and one cancellation in a controlled test shop;
- inspect Supabase logs and function ACLs;
- record the release commit, database migration state and operator actions.

## Current project facts (read-only audit)

A read-only query against the connected project on 2026-12-16 returned:
- `barber.bookings.barber_id` is not present;
- one legacy shop-wide unique booking index is present;
- no user-defined trigger is attached to `barber.bookings`.

Therefore production is still on the legacy schema. No rollback action is
currently needed, and none of the multi-professional SQL drafts has been
applied. This document is a runbook design, not proof of a rehearsed rollback.


## Deployment pause requirement

Phase 1 backfills current bookings but legacy writers only begin assigning
`barber_id` after Phase 4. Pause public and owner booking writes before Phase 1
and keep them paused until Phase 4 has committed, smoke tests pass, and the
preflight reports zero NULL/invalid assignments. Do not expose Phase 3 block
administration before legacy writers are upgraded; otherwise a legacy booking
with NULL `barber_id` could evade the block-conflict query.
