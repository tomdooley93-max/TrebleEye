-- Behörighetsnivån Funktionär: egen kod som bara får ändra matchprotokollet.
-- Koden ligger i en egen tabell. svanen_check, svanen_save, svanen_save2 och svanen_set_pin
-- läser bara svanen_admin, så en funktionärskod nekas där.
create table if not exists public.svanen_staff(
  id int primary key check (id = 1),
  pin_hash text
);
alter table public.svanen_staff enable row level security;
revoke all on public.svanen_staff from anon, authenticated;

create or replace function public.svanen_staff_check(p_pin text) returns boolean
language sql stable security definer set search_path to 'public', 'extensions' as $$
  select exists(select 1 from public.svanen_staff where pin_hash = extensions.crypt(lower(trim(p_pin)), pin_hash));
$$;
revoke all on function public.svanen_staff_check(text) from public, anon, authenticated;

-- Vilken nivå koden ger. "staff" (om en funktionärskod finns) visas bara för tävlingsledningen.
create or replace function public.svanen_login(p_pin text) returns jsonb
language plpgsql stable security definer set search_path to '' as $$
begin
  if public.svanen_check(p_pin) then
    return jsonb_build_object('role', 'admin', 'staff', exists(select 1 from public.svanen_staff where pin_hash is not null));
  end if;
  if public.svanen_staff_check(p_pin) then return jsonb_build_object('role', 'staff'); end if;
  return jsonb_build_object('role', null);
end $$;

-- Tävlingsledningen sätter, byter eller stänger av (null) funktionärskoden.
create or replace function public.svanen_set_staff_pin(p_pin text, p_new text) returns boolean
language plpgsql security definer set search_path to '' as $$
begin
  if not public.svanen_check(p_pin) then raise exception 'fel kod' using errcode = '28000'; end if;
  if p_new is not null then
    if length(trim(p_new)) < 6 then raise exception 'Koden måste vara minst 6 tecken'; end if;
    if public.svanen_check(p_new) then raise exception 'Välj en annan kod än tävlingsledningens'; end if;
  end if;
  insert into public.svanen_staff(id, pin_hash)
  values (1, case when p_new is not null then extensions.crypt(lower(trim(p_new)), extensions.gen_salt('bf')) end)
  on conflict (id) do update set pin_hash = excluded.pin_hash;
  return p_new is not null;
end $$;

-- Som förut, men koden får inte bli samma som funktionärernas: då skulle de få full behörighet.
create or replace function public.svanen_set_pin(p_old text, p_new text) returns boolean
language plpgsql security definer set search_path to 'public', 'extensions' as $$
begin
  if not public.svanen_check(p_old) then raise exception 'fel kod' using errcode = '28000'; end if;
  if length(trim(p_new)) < 6 then raise exception 'koden måste vara minst 6 tecken'; end if;
  if public.svanen_staff_check(p_new) then raise exception 'Välj en annan kod än funktionärernas'; end if;
  update public.svanen_admin set pin_hash = extensions.crypt(lower(trim(p_new)), extensions.gen_salt('bf')) where id = 1;
  return true;
end $$;

-- Nytt läge = serverns läge plus det en funktionär får ändra: matcher, Jäger-shots och
-- kopplingen mellan match och spelschema. Allt annat i p_new ignoreras.
create or replace function public.svanen_staff_apply(p_cur jsonb, p_new jsonb) returns jsonb
language plpgsql immutable set search_path to '' as $$
declare
  r jsonb := p_cur;
  cm jsonb := case when jsonb_typeof(p_cur->'matches') = 'array' then p_cur->'matches' else '[]' end;
  nm jsonb := p_new->'matches';
  ms jsonb; x jsonb;
begin
  if jsonb_typeof(nm) is distinct from 'array' then raise exception 'ogiltigt'; end if;
  with n as (
    select distinct on (e->>'id') e, o from jsonb_array_elements(nm) with ordinality t(e, o)
    where jsonb_typeof(e) = 'object' and e->>'id' is not null
      and jsonb_typeof(e->'events') = 'array' and jsonb_typeof(e->'clock') = 'object'
      and e->>'status' in ('live', 'done')
    order by e->>'id', o
  ), c as (
    select e, o from jsonb_array_elements(cm) with ordinality t(e, o)
  ), u as (
    -- Befintlig match: lag och plats i schemat ligger fast
    select 0 grp, n.o, (n.e - 'fx') || jsonb_strip_nulls(jsonb_build_object('home', c.e->'home', 'away', c.e->'away', 'fx', c.e->'fx')) e
    from n join c on c.e->>'id' = n.e->>'id'
    union all
    -- Ny match mellan två olika lag som finns
    select 0, n.o, n.e from n
    where not exists (select 1 from c where c.e->>'id' = n.e->>'id')
      and n.e->>'home' <> n.e->>'away'
      and (select count(*) from jsonb_array_elements(p_cur->'teams') t where t->>'id' in (n.e->>'home', n.e->>'away')) = 2
    union all
    -- Saknad match behålls. Bara en nyss startad match utan händelser får tas bort.
    select 1, c.o, c.e from c
    where not exists (select 1 from n where n.e->>'id' = c.e->>'id')
      and not (c.e->>'status' = 'live' and jsonb_array_length(c.e->'events') = 0
               and not exists (select 1 from jsonb_array_elements(nm) y where y->>'id' = c.e->>'id'))
  )
  select coalesce(jsonb_agg(e order by grp, o), '[]') into ms from u;
  r := jsonb_set(r, '{matches}', ms);

  if p_new ? 'jagerLive' then r := jsonb_set(r, '{jagerLive}', p_new->'jagerLive'); else r := r - 'jagerLive'; end if;

  if jsonb_typeof(p_new->'jx') = 'array' then
    select coalesce(jsonb_agg(e order by o), '[]') into x from jsonb_array_elements(p_new->'jx') with ordinality t(e, o)
    where e->>'id' is not null
      and not exists (select 1 from jsonb_array_elements(coalesce(p_cur->'jx', '[]')) y where y->>'id' = e->>'id');
    if x <> '[]' then r := jsonb_set(r, '{jx}', coalesce(p_cur->'jx', '[]') || x); end if;
  end if;

  if jsonb_typeof(p_cur->'sched'->'fixtures') = 'array' then
    select coalesce(jsonb_agg(f || jsonb_build_object('matchId', coalesce(
      (select m->'id' from jsonb_array_elements(ms) m
        where m->>'fx' = f->>'id' and m->>'id' = (
          select nf->>'matchId' from jsonb_array_elements(
            case when jsonb_typeof(p_new->'sched'->'fixtures') = 'array' then p_new->'sched'->'fixtures' else '[]' end) nf
          where nf->>'id' = f->>'id' limit 1) limit 1),
      (select m->'id' from jsonb_array_elements(ms) m where m->>'id' = f->>'matchId' limit 1),
      'null'::jsonb)) order by o), '[]') into x
    from jsonb_array_elements(p_cur->'sched'->'fixtures') with ordinality t(f, o);
    r := jsonb_set(r, '{sched,fixtures}', x);
  end if;
  return r;
end $$;
revoke all on function public.svanen_staff_apply(jsonb, jsonb) from public, anon, authenticated;

-- Samma protokoll som svanen_save2. Blev det sparade något annat än det skickade följer det med i "state".
create or replace function public.svanen_save_staff(p_pin text, p_state jsonb, p_base timestamptz) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare cur public.svanen_state%rowtype; t timestamptz; r jsonb;
begin
  if not public.svanen_staff_check(p_pin) then raise exception 'fel kod' using errcode = '28000'; end if;
  if p_state is null or jsonb_typeof(p_state) <> 'object' then raise exception 'ogiltigt'; end if;
  if octet_length(p_state::text) > 1000000 then raise exception 'för stort'; end if;
  select * into cur from public.svanen_state where id = 'main' for update;
  if not found then raise exception 'ingen turnering'; end if;
  if p_base is distinct from cur.updated_at then
    return jsonb_build_object('ok', false, 'at', cur.updated_at, 'state', cur.state);
  end if;
  r := public.svanen_staff_apply(cur.state, p_state);
  t := greatest(clock_timestamp(), cur.updated_at + interval '1 millisecond');
  update public.svanen_state set state = r, updated_at = t where id = 'main';
  if r = p_state then return jsonb_build_object('ok', true, 'at', t); end if;
  return jsonb_build_object('ok', true, 'at', t, 'state', r);
end $$;

revoke all on function public.svanen_login(text), public.svanen_set_staff_pin(text, text), public.svanen_save_staff(text, jsonb, timestamptz) from public;
grant execute on function public.svanen_login(text), public.svanen_set_staff_pin(text, text), public.svanen_save_staff(text, jsonb, timestamptz) to anon, authenticated;
