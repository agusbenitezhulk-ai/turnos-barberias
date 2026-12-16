-- DRAFT ONLY — Phase 2: professional-aware availability and booking RPCs.
-- Do not apply to production yet.
--
-- IMPORTANT CUTOVER DEPENDENCIES:
-- 1) Phase 1 schema must exist first.
-- 2) The legacy UNIQUE index barber.bookings_slot currently enforces
--    (shop_id, day, slot) across the entire shop. It MUST NOT be dropped until
--    every legacy booking path has been upgraded/wrapped to assign a barber_id.
-- 3) Before enabling parallel bookings, replace that legacy index with a
--    partial unique index on (shop_id, barber_id, day, slot), and ensure all
--    booking writers lock the same barber row before checking overlaps/inserting.
-- 4) Existing frontend still calls barber_slots/barber_book/barber_free/barber_add.
--    These new *_for RPCs are not used by the current UI.
--
-- This file intentionally adds new RPC names only. It does not alter existing
-- RPCs, indexes, grants, or production data.

begin;

-- Public client availability for one active professional.
create or replace function public.barber_slots_for(
  p_slug text,
  p_barber_id bigint,
  p_day date
)
returns text[]
language sql
stable
security definer
set search_path to ''
as $function$
  select coalesce(array_agg(to_char(g, 'HH24:MI') order by g), '{}')
  from barber.shops s
  join barber.barbers pr
    on pr.shop_id = s.id
   and pr.id = p_barber_id
   and pr.active
  join barber.barber_weekly_hours wh
    on wh.barber_id = pr.id
   and wh.active
   and wh.day_of_week = extract(dow from p_day)::smallint
  cross join lateral generate_series(
    p_day + wh.opens,
    p_day + wh.closes - make_interval(mins => s.slot_min),
    make_interval(mins => s.slot_min)
  ) g
  where s.slug = p_slug
    and p_day between
      (now() at time zone 'America/Argentina/Buenos_Aires')::date
      and (now() at time zone 'America/Argentina/Buenos_Aires')::date + 14
    and g > now() at time zone 'America/Argentina/Buenos_Aires'
    and not exists (
      select 1
      from barber.barber_blocks bl
      where bl.barber_id = pr.id
        and bl.block_date = p_day
        and (
          bl.all_day
          or (
            bl.starts_at < (g + make_interval(mins => s.slot_min))::time
            and bl.ends_at > g::time
          )
        )
    )
    and not exists (
      select 1
      from barber.bookings b
      where b.shop_id = s.id
        and b.barber_id = pr.id
        and not b.cancelled
        and b.day = p_day
        and b.slot < (g + make_interval(mins => s.slot_min))::time
        and b.slot + make_interval(mins => s.slot_min) > g::time
    )
$function$;

-- Private availability for the shop owner, using the same schedule and
-- conflict rules as the public function.
create or replace function public.barber_free_for(
  p_slug text,
  p_key text,
  p_barber_id bigint,
  p_day date
)
returns text[]
language plpgsql
security definer
set search_path to ''
as $function$
declare
  s barber.shops := barber.auth(p_slug, p_key);
begin
  if not exists (
    select 1 from barber.barbers pr
    where pr.id = p_barber_id and pr.shop_id = s.id and pr.active
  ) then
    raise exception 'Profesional no disponible';
  end if;

  return public.barber_slots_for(p_slug, p_barber_id, p_day);
end
$function$;

-- Customer booking for a selected professional.
-- The professional row lock serializes concurrent booking attempts for that
-- professional. Different professionals can be processed independently once
-- the legacy shop-wide unique index is replaced at final cutover.
create or replace function public.barber_book_for(
  p_slug text,
  p_barber_id bigint,
  p_service bigint,
  p_day date,
  p_slot text,
  p_name text,
  p_phone text
)
returns uuid
language plpgsql
security definer
set search_path to ''
as $function$
declare
  s barber.shops;
  t uuid;
  ph text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
  pr barber.barbers;
begin
  select * into s from barber.shops where slug = p_slug;
  if not found then raise exception 'Barbería no encontrada'; end if;

  -- Shared configuration lock allows concurrent bookings across professionals,
  -- but serializes them against shop-wide slot_min changes and professional creation.
  perform pg_advisory_xact_lock_shared(
    hashtextextended('barber-shop-config:' || s.id::text, 0)
  );

  select * into pr
  from barber.barbers
  where id = p_barber_id and shop_id = s.id and active
  for update;
  if not found then raise exception 'Profesional no disponible'; end if;

  if not exists (
    select 1 from barber.services
    where id = p_service and shop_id = s.id and active
  ) then
    raise exception 'Servicio no disponible';
  end if;

  if p_slot is null
     or not (p_slot = any(public.barber_slots_for(p_slug, p_barber_id, p_day))) then
    raise exception 'Ese horario ya no está disponible';
  end if;

  if length(ph) not between 8 and 15
     or length(trim(coalesce(p_name, ''))) not between 2 and 60 then
    raise exception 'Revisá tu nombre y WhatsApp';
  end if;

  -- Preserve shop-wide anti-abuse limits under concurrency across professionals.
  -- The short transaction-scoped lock serializes public booking inserts for this shop.
  perform pg_advisory_xact_lock(
    hashtextextended('barber-public-booking:' || s.id::text, 0)
  );

  if (
    select count(*)
    from barber.bookings
    where shop_id = s.id
      and phone = ph
      and not cancelled
      and day + slot > now() at time zone 'America/Argentina/Buenos_Aires'
  ) >= 2 then
    raise exception 'Ya tenés 2 turnos reservados';
  end if;

  if (
    select count(*)
    from barber.bookings
    where shop_id = s.id
      and created_at > now() - interval '1 hour'
  ) >= 20 then
    raise exception 'Hay muchas reservas seguidas. Probá más tarde';
  end if;

  insert into barber.bookings (
    shop_id, barber_id, service_id, day, slot, client, phone
  )
  values (
    s.id, pr.id, p_service, p_day, p_slot::time, trim(p_name), ph
  )
  returning token into t;

  return t;
end
$function$;

-- Manual booking from the owner panel for a selected professional.
create or replace function public.barber_add_for(
  p_slug text,
  p_key text,
  p_barber_id bigint,
  p_service bigint,
  p_day date,
  p_slot text,
  p_name text,
  p_phone text
)
returns void
language plpgsql
security definer
set search_path to ''
as $function$
declare
  s barber.shops := barber.auth(p_slug, p_key);
  ph text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
  pr barber.barbers;
begin
  -- Shared configuration lock allows concurrent bookings across professionals,
  -- but serializes them against shop-wide slot_min changes and professional creation.
  perform pg_advisory_xact_lock_shared(
    hashtextextended('barber-shop-config:' || s.id::text, 0)
  );

  select * into pr
  from barber.barbers
  where id = p_barber_id and shop_id = s.id and active
  for update;
  if not found then raise exception 'Profesional no disponible'; end if;

  if not exists (
    select 1 from barber.services
    where id = p_service and shop_id = s.id and active
  ) then
    raise exception 'Servicio no disponible';
  end if;

  if p_slot is null
     or not (p_slot = any(public.barber_free_for(p_slug, p_key, p_barber_id, p_day))) then
    raise exception 'Ese horario ya no está disponible';
  end if;

  if length(trim(coalesce(p_name, ''))) not between 2 and 60
     or (ph <> '' and length(ph) not between 8 and 15) then
    raise exception 'Revisá el nombre y el WhatsApp';
  end if;

  insert into barber.bookings (
    shop_id, barber_id, service_id, day, slot, client, phone
  )
  values (
    s.id, pr.id, p_service, p_day, p_slot::time, trim(p_name), ph
  );
end
$function$;


-- Explicit RPC exposure: these browser-facing functions use the anon role.
-- Do not leave the PostgreSQL default PUBLIC EXECUTE grant in place.
revoke all on function public.barber_slots_for(text, bigint, date) from public, authenticated;
revoke all on function public.barber_free_for(text, text, bigint, date) from public, authenticated;
revoke all on function public.barber_book_for(text, bigint, bigint, date, text, text, text) from public, authenticated;
revoke all on function public.barber_add_for(text, text, bigint, bigint, date, text, text, text) from public, authenticated;
grant execute on function public.barber_slots_for(text, bigint, date) to anon, service_role;
grant execute on function public.barber_free_for(text, text, bigint, date) to anon, service_role;
grant execute on function public.barber_book_for(text, bigint, bigint, date, text, text, text) to anon, service_role;
grant execute on function public.barber_add_for(text, text, bigint, bigint, date, text, text, text) to anon, service_role;

commit;

-- Before release, add owner RPCs to manage professionals, weekly hours and
-- blocks; extend barber_panel with professional IDs/names; then update the
-- frontend to select a professional and pass barber_id to the *_for RPCs.
-- Finally replace the old shop-wide booking index only after every legacy
-- write path has been made safe and tested under concurrent requests.
