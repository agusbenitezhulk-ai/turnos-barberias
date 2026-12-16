-- DRAFT ONLY — Phase 1: additive multi-professional schema.
-- Review and test against a Supabase development branch before applying to production.
-- Intentionally does NOT replace the legacy booking unique index or alter RPC functions.
-- This keeps the current frontend operational, but simultaneous same-time bookings
-- across different professionals remain disabled until the RPC cutover phase.

begin;

create table barber.barbers (
  id bigint generated always as identity primary key,
  shop_id bigint not null references barber.shops(id) on delete cascade,
  name text not null check (length(btrim(name)) between 2 and 60),
  specialty text not null default '' check (length(specialty) <= 80),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  constraint barbers_shop_id_id_key unique (shop_id, id)
);

create index barbers_shop_active_idx
  on barber.barbers (shop_id, active, id);

create table barber.barber_weekly_hours (
  id bigint generated always as identity primary key,
  barber_id bigint not null references barber.barbers(id) on delete cascade,
  day_of_week smallint not null check (day_of_week between 0 and 6),
  opens time not null,
  closes time not null,
  active boolean not null default true,
  constraint barber_weekly_hours_range_check check (closes > opens),
  constraint barber_weekly_hours_barber_day_key unique (barber_id, day_of_week)
);

create table barber.barber_blocks (
  id bigint generated always as identity primary key,
  barber_id bigint not null references barber.barbers(id) on delete cascade,
  block_date date not null,
  all_day boolean not null default false,
  starts_at time,
  ends_at time,
  reason text not null default '' check (length(reason) <= 160),
  created_at timestamptz not null default now(),
  constraint barber_blocks_range_check check (
    (all_day and starts_at is null and ends_at is null)
    or
    (not all_day and starts_at is not null and ends_at is not null and ends_at > starts_at)
  )
);

create index barber_blocks_barber_date_idx
  on barber.barber_blocks (barber_id, block_date);

-- Nullable during rollout: legacy RPCs do not yet populate barber_id.
alter table barber.bookings
  add column barber_id bigint;

-- Enforce shop ownership at the database layer: a booking cannot point
-- to a professional belonging to a different shop, even if a future RPC
-- accidentally omits its shop-scoping predicate.
alter table barber.bookings
  add constraint bookings_shop_barber_fkey
  foreign key (shop_id, barber_id)
  references barber.barbers(shop_id, id)
  on delete restrict;

-- Create one initial professional per existing shop.
insert into barber.barbers (shop_id, name, specialty)
select s.id, 'Profesional principal', ''
from barber.shops s
where not exists (
  select 1 from barber.barbers b where b.shop_id = s.id
);

-- Preserve all historical appointments by assigning them to that initial professional.
update barber.bookings bk
set barber_id = b.id
from barber.barbers b
where b.shop_id = bk.shop_id
  and bk.barber_id is null;

-- Seed the initial professional's weekly hours from the shop's current schedule.
-- PostgreSQL DOW: Sunday=0 ... Saturday=6.
insert into barber.barber_weekly_hours (barber_id, day_of_week, opens, closes)
select b.id, d.day_no::smallint, s.opens, s.closes
from barber.barbers b
join barber.shops s on s.id = b.shop_id
cross join generate_series(0, 6) as d(day_no)
where d.day_no = any(s.days)
on conflict (barber_id, day_of_week) do nothing;

create index bookings_barber_day_idx
  on barber.bookings (barber_id, day, slot)
  where not cancelled;

-- Defense in depth for private schema tables. No public policies or grants are added.
alter table barber.barbers enable row level security;
alter table barber.barber_weekly_hours enable row level security;
alter table barber.barber_blocks enable row level security;

comment on table barber.barbers is
  'Professionals belonging to a shop; bookings reference the assigned professional.';
comment on table barber.barber_weekly_hours is
  'Weekly opening hours per professional; day_of_week uses PostgreSQL DOW (Sunday=0).';
comment on table barber.barber_blocks is
  'Date-specific full-day or partial-day unavailability for a professional.';
comment on column barber.bookings.barber_id is
  'Nullable only during phased rollout; backfilled historical bookings use the initial professional.';

commit;
