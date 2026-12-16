# Multi-professional test plan

Status: test specification only. These tests have NOT been executed. Run only on
a disposable Supabase project/database populated with synthetic data.

## Preconditions

1. Create one test shop with two active professionals A and B.
2. Give both professionals identical weekday hours, and create one active service.
3. Use a date within the next 14 days, a valid future slot, and synthetic phone
   numbers. Confirm the test database has all four SQL phases applied.
4. Keep the original shop-wide unique index for the first set of tests.

## Functional tests

| ID | Scenario | Expected result |
| --- | --- | --- |
| F01 | Public professional list | Only active professionals are returned; no owner secrets |
| F02 | A and B have different weekdays | Customer calendar changes when professional changes |
| F03 | Disabled weekday | No public or owner slots are returned that day |
| F04 | Full-day block | No slots are returned for that professional/date |
| F05 | Partial block | Only slots overlapping the block are removed |
| F06 | Block overlaps an existing booking | Block creation is rejected |
| F07 | Schedule edit with duplicate DOW | Rejected; previous schedule remains intact |
| F08 | Schedule edit with close <= open | Rejected; previous schedule remains intact |
| F09 | Inactive professional | Public availability and booking are rejected |
| F10 | Cross-shop professional ID | Owner RPC rejects the ID |
| F11 | Legacy customer booking | Assigned to active professional with smallest ID |
| F12 | Legacy manual booking | Assigned to same default professional |
| F13 | New shop onboarding | Initial professional and default weekly hours are created |
| F14 | Save shop profile/services | Existing individual professional schedules remain unchanged |

## Concurrency tests

Run each pair from two independent database sessions, synchronized with a
barrier so the RPC calls overlap in time.

| ID | Session A | Session B | Expected result |
| --- | --- | --- | --- |
| C01 | Book A at 10:00 | Book A at 10:00 | Exactly one succeeds |
| C02 | Book A at 10:00 | Book B at 10:00 | Before index cutover: one fails on legacy global unique index |
| C03 | After test-only index cutover, book A at 10:00 | Book B at 10:00 | Both succeed |
| C04 | Book A at 10:00 | Manual-add A at 10:00 | Exactly one succeeds |
| C05 | Block A at 10:00–11:00 | Book A at 10:00 | One operation wins; no overlapping booking/block state |
| C06 | Edit A weekly hours | Book A using old schedule | Operations serialize; no booking outside committed schedule |
| C07 | Deactivate A | Book A | Operations serialize; no booking accepted after deactivation commits |
| C08 | Same phone books A and B concurrently, already has 1 future booking | Both attempts | At most one new booking succeeds; limit of 2 is preserved |
| C09 | 19 recent shop bookings exist | Two public bookings at different professionals | At most one new booking succeeds; shop limit of 20 is preserved |
| C10 | Different professionals, different slots | Concurrent public bookings | Both can complete; per-shop anti-abuse lock is short-lived |

The shop-scoped advisory lock intentionally serializes public booking inserts
briefly so the existing per-phone and per-shop anti-abuse limits cannot be
bypassed by booking different professionals concurrently. Per-professional row
locks continue to protect schedule, block, and overlap checks.

## Index cutover test

Do not run against production. In a separate disposable database:
1. Verify every booking writer inserts a valid `barber_id`.
2. Verify no active booking has NULL or cross-shop `barber_id`.
3. Verify no duplicate active (shop, professional, day, start-time) tuples.
4. Replace the global index with a partial unique index on
   `(shop_id, barber_id, day, slot) WHERE NOT cancelled`.
5. Run C01–C10 again.
6. Test interval overlap, not only equal start times (e.g. a 10:00 booking
   lasting 45 minutes against a 10:30 request).
7. Confirm cancelled bookings do not reserve a slot and historical bookings
   remain assigned.

## Rollback checklist

- Stop frontend rollout and restore the previous frontend build.
- Keep the global unique index in place unless the full cutover has passed.
- Do not delete professional rows or booking rows as rollback cleanup.
- If a test-only index cutover fails, restore the original global unique index
  after checking for cross-professional duplicate slots.
- Revert only the draft migration in the disposable database; never replay
  destructive rollback SQL against production without a separately reviewed plan.
- Verify booking counts, cancellation states, tokens and professional IDs
  before and after rollback.

## RPC permissions

After applying phases 2 and 3 in development, verify:
- New RPCs are executable by `anon` and `service_role`.
- New RPCs are not executable by `PUBLIC` or `authenticated`.
- Existing legacy RPC ACLs are unchanged.
- The Supabase security advisor no longer flags new multi-professional RPCs as
  PUBLIC-executable; legacy warnings are reviewed separately.

## Current verification status

- Static review only; no PostgreSQL parser/test database is available in this
  workflow.
- No concurrency test has been run.
- No SQL from these draft files has been applied to the connected production
  project.
