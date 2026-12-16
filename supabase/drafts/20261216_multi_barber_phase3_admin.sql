-- DRAFT ONLY — Phase 3: owner administration RPCs for professionals.
-- Requires Phase 1 schema. Additive only: does not alter legacy RPCs/indexes/data.
-- Do not apply to production until reviewed and tested on a development database.
--
-- Every owner RPC authenticates with barber.auth(slug, key), scopes IDs to the
-- authenticated shop, and runs SECURITY DEFINER with an empty search_path.

begin;

-- List professionals and their weekly hours for the authenticated shop.
create or replace function public.barber_professionals_panel(
  p_slug text,
  p_key text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  s barber.shops := barber.auth(p_slug, p_key);
  result jsonb;
begin
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'id', pr.id,
        'name', pr.name,
        'specialty', pr.specialty,
        'active', pr.active,
        'created_at', pr.created_at,
        'weekly_hours', coalesce((
          select jsonb_agg(
            jsonb_build_object(
              'day_of_week', wh.day_of_week,
              'opens', to_char(wh.opens, 'HH24:MI'),
              'closes', to_char(wh.closes, 'HH24:MI'),
              'active', wh.active
            ) order by wh.day_of_week
          )
          from barber.barber_weekly_hours wh
          where wh.barber_id = pr.id
        ), '[]'::jsonb)
      ) order by pr.id
    ),
    '[]'::jsonb
  )
  into result
  from barber.barbers pr
  where pr.shop_id = s.id;

  return result;
end
$function$;

-- Edit an existing professional only. Creation must use the atomic
-- barber_professional_save_with_hours RPC so a new professional cannot be
-- committed without its intended weekly schedule.
create or replace function public.barber_professional_save(
  p_slug text,
  p_key text,
  p_barber_id bigint,
  p_name text,
  p_specialty text,
  p_active boolean
)
returns bigint
language plpgsql
security definer
set search_path to ''
as $function$
declare
  s barber.shops := barber.auth(p_slug, p_key);
  saved_id bigint;
begin
  if p_barber_id is null then
    raise exception 'Para crear un profesional, guardá también sus horarios';
  end if;
  if p_name is null or length(btrim(p_name)) not between 2 and 60 then
    raise exception 'El nombre debe tener entre 2 y 60 caracteres';
  end if;
  if length(coalesce(p_specialty, '')) > 80 then
    raise exception 'La especialidad no puede superar 80 caracteres';
  end if;

  -- Serialize activation/deactivation and edits with bookings/blocks/schedule writes.
  perform 1
  from barber.barbers
  where id = p_barber_id and shop_id = s.id
  for update;
  if not found then
    raise exception 'Profesional no encontrado en esta barbería';
  end if;

  update barber.barbers
  set name = btrim(p_name),
      specialty = coalesce(btrim(p_specialty), ''),
      active = coalesce(p_active, true)
  where id = p_barber_id and shop_id = s.id
  returning id into saved_id;

  if saved_id is null then
    raise exception 'Profesional no encontrado en esta barbería';
  end if;

  return saved_id;
end
$function$;

-- Replace a professional's complete weekly schedule atomically.
-- p_hours format: [{"day_of_week":1,"opens":"09:00","closes":"18:00","active":true}]
-- An empty array clears the schedule. Omitted days are treated as closed.
create or replace function public.barber_professional_hours_save(
  p_slug text,
  p_key text,
  p_barber_id bigint,
  p_hours jsonb
)
returns void
language plpgsql
security definer
set search_path to ''
as $function$
declare
  s barber.shops := barber.auth(p_slug, p_key);
  item jsonb;
  day_no integer;
  open_time time;
  close_time time;
  active_days integer := 0;
  seen_days integer[] := array[]::integer[];
begin
  -- Use the same per-professional lock as booking/block creation so a schedule
  -- change cannot race with a booking being validated against the old schedule.
  perform 1
  from barber.barbers
  where id = p_barber_id and shop_id = s.id
  for update;
  if not found then
    raise exception 'Profesional no encontrado en esta barbería';
  end if;

  if p_hours is null or jsonb_typeof(p_hours) <> 'array' then
    raise exception 'El horario debe ser una lista de hasta 7 días';
  end if;
  if jsonb_array_length(p_hours) < 1 or jsonb_array_length(p_hours) > 7 then
    raise exception 'Configurá al menos un día y como máximo siete';
  end if;

  for item in select value from jsonb_array_elements(p_hours)
  loop
    if jsonb_typeof(item) <> 'object'
       or not (item ? 'day_of_week')
       or not (item ? 'opens')
       or not (item ? 'closes')
       or (item ? 'active' and jsonb_typeof(item->'active') <> 'boolean') then
      raise exception 'Cada día requiere day_of_week, opens y closes';
    end if;

    day_no := (item->>'day_of_week')::integer;
    open_time := (item->>'opens')::time;
    close_time := (item->>'closes')::time;

    if day_no < 0 or day_no > 6 or day_no = any(seen_days) then
      raise exception 'Día inválido o repetido (usar 0 domingo a 6 sábado)';
    end if;
    if close_time <= open_time then
      raise exception 'La hora de cierre debe ser posterior a la apertura';
    end if;

    if coalesce((item->>'active')::boolean, true) then
      active_days := active_days + 1;
    end if;
    seen_days := array_append(seen_days, day_no);
  end loop;
  if active_days = 0 then
    raise exception 'El profesional debe tener al menos un día activo';
  end if;

  -- Validation is complete before replacing any existing rows.
  delete from barber.barber_weekly_hours where barber_id = p_barber_id;

  for item in select value from jsonb_array_elements(p_hours)
  loop
    insert into barber.barber_weekly_hours (
      barber_id, day_of_week, opens, closes, active
    )
    values (
      p_barber_id,
      (item->>'day_of_week')::smallint,
      (item->>'opens')::time,
      (item->>'closes')::time,
      coalesce((item->>'active')::boolean, true)
    );
  end loop;
end
$function$;

-- List date-specific blocks for one professional.
create or replace function public.barber_professional_blocks(
  p_slug text,
  p_key text,
  p_barber_id bigint,
  p_from date,
  p_to date
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  s barber.shops := barber.auth(p_slug, p_key);
  result jsonb;
begin
  if p_from is null or p_to is null
     or p_to < p_from or p_to > p_from + 180 then
    raise exception 'El rango debe ser válido y no puede superar 180 días';
  end if;
  if not exists (
    select 1 from barber.barbers
    where id = p_barber_id and shop_id = s.id
  ) then
    raise exception 'Profesional no encontrado en esta barbería';
  end if;

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'id', bl.id,
        'date', bl.block_date,
        'all_day', bl.all_day,
        'starts_at', case when bl.starts_at is null then null else to_char(bl.starts_at, 'HH24:MI') end,
        'ends_at', case when bl.ends_at is null then null else to_char(bl.ends_at, 'HH24:MI') end,
        'reason', bl.reason
      ) order by bl.block_date, bl.starts_at
    ),
    '[]'::jsonb
  )
  into result
  from barber.barber_blocks bl
  where bl.barber_id = p_barber_id
    and bl.block_date between p_from and p_to;

  return result;
end
$function$;

-- Add a full-day or partial-day block.
create or replace function public.barber_professional_block_add(
  p_slug text,
  p_key text,
  p_barber_id bigint,
  p_date date,
  p_all_day boolean,
  p_starts_at time,
  p_ends_at time,
  p_reason text
)
returns bigint
language plpgsql
security definer
set search_path to ''
as $function$
declare
  s barber.shops := barber.auth(p_slug, p_key);
  pr barber.barbers;
  new_id bigint;
begin
  -- This routine validates booking overlap using shop.slot_min. Share the
  -- configuration lock before the professional row lock so barber_save cannot
  -- change slot_min midway through the conflict check.
  perform pg_advisory_xact_lock_shared(
    hashtextextended('barber-shop-config:' || s.id::text, 0)
  );

  select * into pr
  from barber.barbers
  where id = p_barber_id and shop_id = s.id and active
  for update;
  if not found then
    raise exception 'Profesional no disponible';
  end if;
  if p_date is null or p_date < (now() at time zone 'America/Argentina/Buenos_Aires')::date
     or p_date > (now() at time zone 'America/Argentina/Buenos_Aires')::date + 365 then
    raise exception 'La fecha debe estar entre hoy y los próximos 365 días';
  end if;
  if length(coalesce(p_reason, '')) > 160 then
    raise exception 'El motivo no puede superar 160 caracteres';
  end if;
  if coalesce(p_all_day, false) then
    if p_starts_at is not null or p_ends_at is not null then
      raise exception 'Un bloqueo de día completo no lleva horario';
    end if;
    if exists (
      select 1 from barber.bookings bk
      where bk.barber_id = p_barber_id and bk.day = p_date and not bk.cancelled
    ) then
      raise exception 'No se puede bloquear el día: ya hay turnos reservados';
    end if;
  else
    if p_starts_at is null or p_ends_at is null or p_ends_at <= p_starts_at then
      raise exception 'Indicá un rango horario válido';
    end if;
    if exists (
      select 1 from barber.bookings bk
      join barber.shops sh on sh.id = bk.shop_id
      where bk.barber_id = p_barber_id and bk.day = p_date and not bk.cancelled
        and bk.slot < p_ends_at
        and bk.slot + make_interval(mins => sh.slot_min) > p_starts_at
    ) then
      raise exception 'Ese bloqueo se superpone con un turno reservado';
    end if;
  end if;

  -- Reject overlapping blocks as well as booking conflicts. This keeps the
  -- calendar unambiguous for full-day and partial-day unavailability.
  if exists (
    select 1
    from barber.barber_blocks bl
    where bl.barber_id = p_barber_id
      and bl.block_date = p_date
      and (
        coalesce(p_all_day, false)
        or bl.all_day
        or (bl.starts_at < p_ends_at and bl.ends_at > p_starts_at)
      )
  ) then
    raise exception 'Ese bloqueo se superpone con otro bloqueo existente';
  end if;

  insert into barber.barber_blocks (
    barber_id, block_date, all_day, starts_at, ends_at, reason
  )
  values (
    p_barber_id, p_date, coalesce(p_all_day, false),
    p_starts_at, p_ends_at, coalesce(btrim(p_reason), '')
  )
  returning id into new_id;

  return new_id;
end
$function$;

-- Delete a block only if it belongs to a professional in the authenticated shop.
create or replace function public.barber_professional_block_delete(
  p_slug text,
  p_key text,
  p_block_id bigint
)
returns boolean
language plpgsql
security definer
set search_path to ''
as $function$
declare
  s barber.shops := barber.auth(p_slug, p_key);
  target_barber_id bigint;
  affected integer;
begin
  -- Serialize block deletion with bookings, block creation and schedule edits.
  select bl.barber_id into target_barber_id
  from barber.barber_blocks bl
  join barber.barbers pr on pr.id = bl.barber_id
  where bl.id = p_block_id
    and pr.shop_id = s.id;

  if target_barber_id is null then
    return false;
  end if;

  perform 1
  from barber.barbers
  where id = target_barber_id and shop_id = s.id
  for update;

  delete from barber.barber_blocks bl
  where bl.id = p_block_id
    and bl.barber_id = target_barber_id;

  get diagnostics affected = row_count;
  return affected = 1;
end
$function$;


-- Atomic professional + weekly-hours save. Prevents a professional from being
-- left without its intended schedule if the second write would otherwise fail.
create or replace function public.barber_professional_save_with_hours(
  p_slug text,
  p_key text,
  p_barber_id bigint,
  p_name text,
  p_specialty text,
  p_active boolean,
  p_hours jsonb
)
returns bigint
language plpgsql
security definer
set search_path to ''
as $function$
declare
  s barber.shops := barber.auth(p_slug, p_key);
  saved_id bigint;
  item jsonb;
  day_no integer;
  open_time time;
  close_time time;
  active_days integer := 0;
  seen_days integer[] := array[]::integer[];
begin
  if p_name is null or length(btrim(p_name)) not between 2 and 60 then
    raise exception 'El nombre debe tener entre 2 y 60 caracteres';
  end if;
  if length(coalesce(p_specialty, '')) > 80 then
    raise exception 'La especialidad no puede superar 80 caracteres';
  end if;
  if p_hours is null or jsonb_typeof(p_hours) <> 'array' then
    raise exception 'El horario debe ser una lista de hasta 7 días';
  end if;
  if jsonb_array_length(p_hours) < 1 or jsonb_array_length(p_hours) > 7 then
    raise exception 'El horario debe ser una lista de hasta 7 días';
  end if;

  -- Validate every day before making any write.
  for item in select value from jsonb_array_elements(p_hours)
  loop
    if jsonb_typeof(item) <> 'object'
       or not (item ? 'day_of_week')
       or not (item ? 'opens')
       or not (item ? 'closes') then
      raise exception 'Cada día requiere day_of_week, opens y closes';
    end if;
    if jsonb_typeof(item->'day_of_week') <> 'number'
       or jsonb_typeof(item->'opens') <> 'string'
       or jsonb_typeof(item->'closes') <> 'string'
       or (item ? 'active' and jsonb_typeof(item->'active') <> 'boolean') then
      raise exception 'Día y horarios deben tener formatos válidos';
    end if;
    day_no := (item->>'day_of_week')::integer;
    open_time := (item->>'opens')::time;
    close_time := (item->>'closes')::time;
    if day_no is null or day_no < 0 or day_no > 6 or day_no = any(seen_days) then
      raise exception 'Día inválido o repetido (usar 0 domingo a 6 sábado)';
    end if;
    if open_time is null or close_time is null or close_time <= open_time then
      raise exception 'La hora de cierre debe ser posterior a la apertura';
    end if;
    if coalesce((item->>'active')::boolean, true) then
      active_days := active_days + 1;
    end if;
    seen_days := array_append(seen_days, day_no);
  end loop;
  if active_days = 0 then
    raise exception 'El profesional debe tener al menos un día activo';
  end if;

  -- Exclusive configuration lock coordinates professional creation/edits with
  -- slot_min changes; bookings acquire the matching shared lock first.
  perform pg_advisory_xact_lock(
    hashtextextended('barber-shop-config:' || s.id::text, 0)
  );

  if p_barber_id is null then
    insert into barber.barbers (shop_id, name, specialty, active)
    values (s.id, btrim(p_name), coalesce(btrim(p_specialty), ''), coalesce(p_active, true))
    returning id into saved_id;
  else
    perform 1 from barber.barbers
    where id = p_barber_id and shop_id = s.id
    for update;
    if not found then
      raise exception 'Profesional no encontrado en esta barbería';
    end if;
    update barber.barbers
    set name = btrim(p_name),
        specialty = coalesce(btrim(p_specialty), ''),
        active = coalesce(p_active, true)
    where id = p_barber_id and shop_id = s.id
    returning id into saved_id;
  end if;

  delete from barber.barber_weekly_hours where barber_id = saved_id;
  for item in select value from jsonb_array_elements(p_hours)
  loop
    insert into barber.barber_weekly_hours (
      barber_id, day_of_week, opens, closes, active
    )
    values (
      saved_id,
      (item->>'day_of_week')::smallint,
      (item->>'opens')::time,
      (item->>'closes')::time,
      coalesce((item->>'active')::boolean, true)
    );
  end loop;
  return saved_id;
end
$function$;

-- Public directory for the customer booking flow. Exposes only active professional
-- identifiers and display fields; never returns owner keys or private shop data.
create or replace function public.barber_professionals_public(p_slug text)
returns jsonb
language sql
stable
security definer
set search_path to ''
as $function$
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'id', pr.id,
        'name', pr.name,
        'specialty', pr.specialty,
        'weekly_hours', coalesce((
          select jsonb_agg(wh.day_of_week order by wh.day_of_week)
          from barber.barber_weekly_hours wh
          where wh.barber_id = pr.id and wh.active
        ), '[]'::jsonb)
      ) order by pr.id
    ),
    '[]'::jsonb
  )
  from barber.shops s
  join barber.barbers pr on pr.shop_id = s.id and pr.active
  where s.slug = p_slug
$function$;


-- Professional-aware owner agenda. Kept separate from barber_panel so the
-- legacy response contract remains untouched while the frontend is migrated.
create or replace function public.barber_professional_bookings_panel(
  p_slug text,
  p_key text
)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  s barber.shops := barber.auth(p_slug, p_key);
  result jsonb;
begin
  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'id', bk.id,
        'day', bk.day,
        'slot', to_char(bk.slot, 'HH24:MI'),
        'client', bk.client,
        'phone', bk.phone,
        'service', sv.name,
        'barber_id', bk.barber_id,
        'barber_name', pr.name
      ) order by bk.day, bk.slot
    ),
    '[]'::jsonb
  )
  into result
  from barber.bookings bk
  left join barber.services sv on sv.id = bk.service_id
  left join barber.barbers pr on pr.id = bk.barber_id
  where bk.shop_id = s.id
    and not bk.cancelled
    and bk.day >= (now() at time zone 'America/Argentina/Buenos_Aires')::date;

  return result;
end
$function$;


-- Explicit RPC exposure. The browser uses anon plus the shop-key checks in
-- owner functions; authenticated has no current frontend use case.
revoke all on function public.barber_professionals_panel(text, text) from public, authenticated;
revoke all on function public.barber_professional_save(text, text, bigint, text, text, boolean) from public, authenticated;
revoke all on function public.barber_professional_save_with_hours(text, text, bigint, text, text, boolean, jsonb) from public, authenticated;
revoke all on function public.barber_professional_hours_save(text, text, bigint, jsonb) from public, authenticated;
revoke all on function public.barber_professional_blocks(text, text, bigint, date, date) from public, authenticated;
revoke all on function public.barber_professional_block_add(text, text, bigint, date, boolean, time, time, text) from public, authenticated;
revoke all on function public.barber_professional_block_delete(text, text, bigint) from public, authenticated;
revoke all on function public.barber_professionals_public(text) from public, authenticated;
revoke all on function public.barber_professional_bookings_panel(text, text) from public, authenticated;
grant execute on function public.barber_professionals_panel(text, text) to anon, service_role;
grant execute on function public.barber_professional_save(text, text, bigint, text, text, boolean) to anon, service_role;
grant execute on function public.barber_professional_save_with_hours(text, text, bigint, text, text, boolean, jsonb) to anon, service_role;
grant execute on function public.barber_professional_hours_save(text, text, bigint, jsonb) to anon, service_role;
grant execute on function public.barber_professional_blocks(text, text, bigint, date, date) to anon, service_role;
grant execute on function public.barber_professional_block_add(text, text, bigint, date, boolean, time, time, text) to anon, service_role;
grant execute on function public.barber_professional_block_delete(text, text, bigint) to anon, service_role;
grant execute on function public.barber_professionals_public(text) to anon, service_role;
grant execute on function public.barber_professional_bookings_panel(text, text) to anon, service_role;

commit;

-- Frontend contract:
-- barber_professionals_panel(slug,key) -> [{id,name,specialty,active,created_at,weekly_hours:[...]}]
-- barber_professional_save(slug,key,barber_id,name,specialty,active) -> bigint (existing rows only)
-- barber_professional_hours_save(slug,key,barber_id,hours_json_array) -> void
-- barber_professional_blocks(slug,key,barber_id,from,to) -> jsonb[]
-- barber_professional_block_add(slug,key,barber_id,date,all_day,starts_at,ends_at,reason) -> bigint
-- barber_professional_block_delete(slug,key,block_id) -> boolean
--
-- EXECUTE is explicitly revoked from PUBLIC/authenticated and granted only
-- to anon/service_role above. Verify these ACLs in development after applying.
