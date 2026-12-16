-- DRAFT ONLY — Phase 4: keep legacy RPC clients compatible with multi-professional data.
-- Requires phases 1–3 to be applied in a disposable development database.
-- DO NOT apply to production. No index is dropped or changed here.
--
-- Compatibility policy:
-- * Old clients that do not send barber_id are routed to the lowest-ID ACTIVE
--   professional of that shop (the original/main professional by default).
-- * New clients continue using the explicit *_for RPCs.
-- * Every booking INSERT in these legacy RPCs now supplies barber_id.
-- * The legacy shop-wide unique index remains in place, so same-time bookings
--   across different professionals are intentionally still blocked until cutover.
--
-- CREATE OR REPLACE retains existing function signatures/return types and
-- normally preserves existing ACLs. Review grants after applying in development.

begin;

-- Legacy public availability now means availability of the default active
-- professional, not a shop-wide aggregate.
create or replace function public.barber_slots(p_slug text, p_day date)
returns text[]
language sql
stable
security definer
set search_path to ''
as $function$
  select coalesce((
    select public.barber_slots_for(p_slug, pr.id, p_day)
    from barber.shops s
    join lateral (
      select b.id
      from barber.barbers b
      where b.shop_id = s.id and b.active
      order by b.id
      limit 1
    ) pr on true
    where s.slug = p_slug
  ), '{}')
$function$;

-- Legacy private availability uses the same default professional.
create or replace function public.barber_free(
  p_slug text,
  p_key text,
  p_day date
)
returns text[]
language plpgsql
security definer
set search_path to ''
as $function$
declare
  s barber.shops := barber.auth(p_slug, p_key);
  pr_id bigint;
begin
  select b.id into pr_id
  from barber.barbers b
  where b.shop_id = s.id and b.active
  order by b.id
  limit 1;

  if pr_id is null then
    raise exception 'No hay un profesional activo';
  end if;

  return public.barber_free_for(p_slug, p_key, pr_id, p_day);
end
$function$;

-- Legacy customer booking: route to the default active professional and lock
-- that professional row before checking availability and inserting.
create or replace function public.barber_book(
  p_slug text,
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
  pr barber.barbers;
  t uuid;
  ph text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
begin
  select * into s from barber.shops where slug = p_slug;
  if not found then
    raise exception 'Barbería no encontrada';
  end if;

  select * into pr
  from barber.barbers
  where shop_id = s.id and active
  order by id
  limit 1
  for update;

  if not found then
    raise exception 'No hay un profesional activo';
  end if;

  if not exists (
    select 1 from barber.services
    where id = p_service and shop_id = s.id and active
  ) then
    raise exception 'Servicio no disponible';
  end if;

  if p_slot is null
     or not (p_slot = any(public.barber_slots_for(p_slug, pr.id, p_day))) then
    raise exception 'Ese horario ya no está disponible';
  end if;

  if length(ph) not between 8 and 15
     or length(trim(coalesce(p_name, ''))) not between 2 and 60 then
    raise exception 'Revisá tu nombre y WhatsApp';
  end if;

  -- Keep the legacy per-shop and per-phone booking limits race-safe when
  -- new and legacy clients book different professionals at the same time.
  perform pg_advisory_xact_lock(
    hashtextextended('barber-public-booking:' || s.id::text, 0)
  );

  if (
    select count(*) from barber.bookings
    where shop_id = s.id
      and phone = ph
      and not cancelled
      and day + slot > now() at time zone 'America/Argentina/Buenos_Aires'
  ) >= 2 then
    raise exception 'Ya tenés 2 turnos reservados';
  end if;

  if (
    select count(*) from barber.bookings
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

-- Legacy manual booking: route to the same default professional and serialize
-- against all other booking/block/schedule writes for that professional.
create or replace function public.barber_add(
  p_slug text,
  p_key text,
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
  pr barber.barbers;
  ph text := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
begin
  select * into pr
  from barber.barbers
  where shop_id = s.id and active
  order by id
  limit 1
  for update;

  if not found then
    raise exception 'No hay un profesional activo';
  end if;

  if not exists (
    select 1 from barber.services
    where id = p_service and shop_id = s.id and active
  ) then
    raise exception 'Servicio no disponible';
  end if;

  if p_slot is null
     or not (p_slot = any(public.barber_free_for(p_slug, p_key, pr.id, p_day))) then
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

-- New shops created through the old onboarding RPC also receive a main
-- professional and a weekly schedule copied from the shop defaults.
create or replace function public.barber_create(
  p_admin text,
  p_slug text,
  p_name text
)
returns text
language plpgsql
security definer
set search_path to ''
as $function$
declare
  k text := left(replace(gen_random_uuid()::text, '-', ''), 20);
  sid bigint;
  pr_id bigint;
  sh barber.shops;
begin
  if not exists (
    select 1 from barber.admins
    where key_hash = sha256(convert_to(p_admin, 'UTF8'))
  ) then
    raise exception 'Código incorrecto';
  end if;

  if p_slug is null or p_slug !~ '^[a-z0-9-]{3,40}$'
     or length(trim(coalesce(p_name, ''))) not between 2 and 60 then
    raise exception 'Revisá el nombre y el link';
  end if;

  if exists (select 1 from barber.shops where slug = p_slug) then
    raise exception 'Ese link ya está usado';
  end if;

  insert into barber.shops (slug, name, key_hash)
  values (p_slug, trim(p_name), sha256(convert_to(k, 'UTF8')))
  returning id into sid;

  insert into barber.services (shop_id, name, price)
  values (sid, 'Corte', 0);

  select * into sh from barber.shops where id = sid;

  insert into barber.barbers (shop_id, name, specialty)
  values (sid, 'Profesional principal', '')
  returning id into pr_id;

  insert into barber.barber_weekly_hours (barber_id, day_of_week, opens, closes)
  select pr_id, d.day_no::smallint, sh.opens, sh.closes
  from generate_series(0, 6) as d(day_no)
  where d.day_no = any(sh.days);

  return k;
end
$function$;


-- Legacy shop settings: preserve profile/service editing without overwriting
-- per-professional schedules. opens/closes/days remain accepted in the JSON
-- payload for old clients, but are intentionally no longer written.
create or replace function public.barber_save(
  p_slug text,
  p_key text,
  p jsonb
)
returns void
language plpgsql
security definer
set search_path to ''
as $function$
declare
  s barber.shops := barber.auth(p_slug, p_key);
  v jsonb;
  service_id bigint;
  slot_minutes integer;
begin
  if p is null or jsonb_typeof(p) <> 'object' then
    raise exception 'Configuración inválida';
  end if;
  if length(trim(coalesce(p->>'name', ''))) not between 2 and 60
     or length(coalesce(p->>'promo', '')) > 160
     or length(coalesce(p->>'descr', '')) > 400 then
    raise exception 'Revisá el nombre, la promo y la descripción';
  end if;
  if jsonb_typeof(p->'services') is distinct from 'array' then
    raise exception 'La lista de servicios es inválida';
  end if;

  slot_minutes := (p->>'slot_min')::integer;
  if slot_minutes is null or slot_minutes < 10 or slot_minutes > 240 then
    raise exception 'Los minutos por turno deben estar entre 10 y 240';
  end if;

  -- Slot length is shop-wide in this version. Lock professionals in stable
  -- order so a slot-length change cannot race with an in-flight booking.
  perform 1
  from barber.barbers
  where shop_id = s.id
  order by id
  for update;

  update barber.shops
  set name = trim(p->>'name'),
      promo = trim(coalesce(p->>'promo', '')),
      descr = coalesce(nullif(trim(p->>'descr'), ''), descr),
      photo = coalesce(p->>'photo', photo),
      slot_min = slot_minutes
  where id = s.id;

  update barber.services set active = false where shop_id = s.id;

  for v in select value from jsonb_array_elements(p->'services')
  loop
    if jsonb_typeof(v) <> 'object'
       or length(trim(coalesce(v->>'name', ''))) not between 2 and 60
       or (v->>'price') is null
       or (v->>'price') !~ '^[0-9]{1,9}
      raise exception 'Revisá el nombre y el precio de cada servicio';
    end if;

    if v->>'id' is null or v->>'id' = '' then
      insert into barber.services(shop_id, name, price)
      values(s.id, trim(v->>'name'), (v->>'price')::integer);
    else
      service_id := (v->>'id')::bigint;
      update barber.services
      set name = trim(v->>'name'), price = (v->>'price')::integer, active = true
      where id = service_id and shop_id = s.id;
      if not found then
        raise exception 'Servicio no encontrado en esta barbería';
      end if;
    end if;
  end loop;
end
$function$;

commit;

-- Fase 4 completa: barber_save también se reemplaza para conservar
-- compatibilidad de perfil/servicios sin pisar agendas individuales.
 then
      raise exception 'Revisá el nombre y el precio de cada servicio';
    end if;

    if v->>'id' is null or v->>'id' = '' then
      insert into barber.services(shop_id, name, price)
      values(s.id, trim(v->>'name'), (v->>'price')::integer);
    else
      service_id := (v->>'id')::bigint;
      update barber.services
      set name = trim(v->>'name'), price = (v->>'price')::integer, active = true
      where id = service_id and shop_id = s.id;
      if not found then
        raise exception 'Servicio no encontrado en esta barbería';
      end if;
    end if;
  end loop;
end
$function$;

commit;

-- Intentionally not replaced in this phase:
-- * barber_save: updates shop profile/services, not bookings. A separate
--   compatibility decision is needed for mapping legacy shop-wide hours onto
--   individual professional schedules without overwriting custom schedules.
-- * barber_cancel / barber_client_cancel / barber_rate: update existing rows
--   only and do not create bookings or change their professional assignment.
-- * barber_panel: legacy response contract remains unchanged; the migrated
--   frontend uses barber_professional_bookings_panel.
--
-- Before release, verify actual function ACLs and all call paths in development.
-- Then test legacy and *_for RPCs together, including concurrent booking attempts.
