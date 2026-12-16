-- DRAFT ONLY — read-only preflight for the multi-professional cutover.
-- Run ONLY in a disposable/development database after phases 1–3.
-- This file contains SELECT statements only: it does not alter schema or data.
-- Any non-zero failure count or unresolved writer must block the index cutover.

-- 1) Confirm required objects exist.
select
  to_regclass('barber.barbers') is not null as barbers_table_exists,
  to_regclass('barber.barber_weekly_hours') is not null as weekly_hours_table_exists,
  to_regclass('barber.barber_blocks') is not null as blocks_table_exists,
  exists (
    select 1
    from information_schema.columns
    where table_schema = 'barber'
      and table_name = 'bookings'
      and column_name = 'barber_id'
  ) as bookings_barber_id_exists;

-- 2) Every booking must be assigned before the final index cutover.
select
  count(*) filter (where barber_id is null) as bookings_without_professional,
  count(*) as total_bookings
from barber.bookings;

-- 3) No booking may point to a professional belonging to another shop,
-- or to a missing professional.
select count(*) as bookings_with_invalid_shop_assignment
from barber.bookings bk
left join barber.barbers pr on pr.id = bk.barber_id
where bk.barber_id is not null
  and (pr.id is null or pr.shop_id <> bk.shop_id);

-- 4) Detect duplicate active starts for the same professional.
-- This should return zero rows before and after cutover.
select shop_id, barber_id, day, slot, count(*) as active_bookings
from barber.bookings
where not cancelled
group by shop_id, barber_id, day, slot
having count(*) > 1
order by day, slot, shop_id, barber_id;

-- 5) Inspect indexes on bookings. The shop-wide legacy unique index must
-- remain until all legacy writers are migrated and concurrency tests pass.
select
  indexname,
  indexdef
from pg_indexes
where schemaname = 'barber'
  and tablename = 'bookings'
order by indexname;

-- 6) Inventory every public function whose definition appears to write to
-- barber.bookings. Review each result manually; dynamic SQL may not be detected.
select
  n.nspname as function_schema,
  p.proname as function_name,
  pg_get_function_identity_arguments(p.oid) as identity_arguments,
  p.prosecdef as security_definer,
  pg_get_functiondef(p.oid) as function_definition
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'public'
  and p.prokind = 'f'
  and (
    lower(pg_get_functiondef(p.oid)) like '%insert into barber.bookings%'
    or lower(pg_get_functiondef(p.oid)) like '%insert into barber.bookings %'
    or lower(pg_get_functiondef(p.oid)) like '%update barber.bookings%'
    or lower(pg_get_functiondef(p.oid)) like '%update barber.bookings %'
    or lower(pg_get_functiondef(p.oid)) like '%delete from barber.bookings%'
  )
order by p.proname, pg_get_function_identity_arguments(p.oid);

-- 7) Check for active bookings attached to inactive professionals.
-- Historical bookings may legitimately reference inactive professionals;
-- active future bookings should be reviewed before release.
select
  bk.id,
  bk.shop_id,
  bk.barber_id,
  bk.day,
  bk.slot,
  pr.active as professional_active
from barber.bookings bk
left join barber.barbers pr on pr.id = bk.barber_id
where not bk.cancelled
  and bk.day >= (now() at time zone 'America/Argentina/Buenos_Aires')::date
  and (pr.id is null or not pr.active)
order by bk.day, bk.slot;

-- Release gate:
-- * bookings_without_professional = 0
-- * bookings_with_invalid_shop_assignment = 0
-- * duplicate active starts query returns no rows
-- * all booking-writing functions have been reviewed and upgraded
-- * active future bookings have valid professional assignments
-- * only then may a separately reviewed cutover script replace the legacy index.
