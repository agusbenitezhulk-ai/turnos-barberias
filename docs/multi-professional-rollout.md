# Multi-professional rollout — Phase 3 admin RPC contract

Status: draft only. This branch is not deployable until the SQL phases are reviewed,
tested on a development database, and the frontend cutover is completed.

## Required order

1. Review/apply Phase 1 schema in a disposable development database.
2. Review/apply Phase 2 availability and booking RPCs.
3. Review/apply Phase 3 owner administration RPCs.
4. Build and test the frontend against that development database.
5. Only after all booking writers are migrated and concurrency tests pass, perform
   the separate final index cutover. Never drop the legacy shop-wide unique index
   as part of these draft phases.

## Owner administration RPCs

All calls use the existing RPC endpoint and the shop's private key.

| RPC | Purpose | Return |
| --- | --- | --- |
| `barber_professionals_public` | Public list of active professionals for customer selection | JSON array |
| `barber_professionals_panel` | List professionals and weekly hours | JSON array |
| `barber_professional_bookings_panel` | Owner agenda with assigned professional names | JSON array |
| `barber_professional_save` | Create/update a professional | bigint ID |
| `barber_professional_hours_save` | Replace one professional's weekly schedule | void |
| `barber_professional_blocks` | List blocks in a date range | JSON array |
| `barber_professional_block_add` | Add full-day or partial-day block | bigint ID |
| `barber_professional_block_delete` | Delete a block owned by this shop | boolean |

### Weekly-hours payload

```json
[
  {"day_of_week":1,"opens":"09:00","closes":"18:00","active":true},
  {"day_of_week":2,"opens":"09:00","closes":"18:00","active":true}
]
```

PostgreSQL DOW is used: Sunday=0, Monday=1, ..., Saturday=6. One time range per
professional per day is supported in this iteration. Send an empty array to clear
the schedule. Days omitted from the array are closed. The public directory RPC
returns the active weekday numbers in `weekly_hours`; the customer calendar and
owner's manual-booking calendar use those individual days rather than the shop-wide
legacy day list.

### Block payload

Full day: `p_all_day=true`, `p_starts_at=null`, `p_ends_at=null`.

Partial day: `p_all_day=false` with a start and end time, where end is later than
start. Blocks are scoped to the professional and date.

## Frontend cutover requirements

- Customer booking flow must call `barber_professionals_public`, select a professional
  before displaying available times, then call `barber_slots_for` and `barber_book_for`.
- Owner manual booking must select a professional and call `barber_free_for` /
  `barber_add_for`.
- Owner panel must use `barber_professionals_panel` and
  `barber_professional_bookings_panel`, and provide create/edit/activate/deactivate,
  weekly schedule editing, and date-block management.
- Existing bookings should display their assigned professional after migration.
  The owner agenda reads `barber_professional_bookings_panel` for the professional
  name while leaving the legacy `barber_panel` response unchanged.
- Do not physically delete professionals with bookings. Deactivate them instead.
- The existing legacy `barber_panel` does not yet include professional labels;
  either extend it in a coordinated migration or add a professional-aware panel RPC.
- The existing customer booking frontend currently discards the returned booking
  token. Preserve or fix that separately; it is not part of the multi-professional
  schema cutover.

## Safety and known limitations

- All three SQL files are additive drafts; none has been executed on Supabase.
- The legacy unique index `barber.bookings_slot` still blocks same-time bookings
  across different professionals. Parallel booking is NOT enabled.
- Phase 3 validates shop ownership through `barber.auth` before reading or changing
  professional data. Do not expose raw tables to anon/authenticated clients.
- Before production, review function EXECUTE grants and add automated tests for
  cross-shop ID attempts, invalid schedules, invalid blocks, inactive professionals,
  and concurrent booking attempts.
- Test daylight/timezone behavior, slot duration, and overlap handling before release.
