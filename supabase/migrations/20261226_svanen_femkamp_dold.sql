-- Femkampen är hemlig för alla utom tävlingsledningen tills ledningen själv visar resultatlistan (fk.show).
-- Gränsen hålls här: publik och funktionärer får läget genom svanen_public, aldrig direkt ur svanen_state.

-- Det publik och funktionärer får se. fk.show = tidpunkten då ledningen visade femkampen, saknas när den är dold.
-- Arkiverade år ligger i "archive" och är alltid synliga.
create or replace function public.svanen_public(s jsonb) returns jsonb
language plpgsql immutable set search_path to '' as $$
declare fk jsonb := s->'fk'; ev jsonb; vis jsonb; sc jsonb;
begin
  if s is null then return null; end if;
  -- "warns" är tillsägelser i femkampen. Matchernas tillsägelser ligger i matcherna.
  if jsonb_typeof(fk->'show') is distinct from 'number' then
    return s || '{"warns":[],"fk":{"events":[],"scores":{},"adj":[]}}';
  end if;
  ev := case when jsonb_typeof(fk->'events') = 'array' then fk->'events' else '[]' end;
  select coalesce(jsonb_agg(e order by o), '[]') into vis
    from jsonb_array_elements(ev) with ordinality t(e, o) where coalesce(e->>'pub', 'true') <> 'false';
  select coalesce(jsonb_object_agg(k, v), '{}') into sc
    from jsonb_each(case when jsonb_typeof(fk->'scores') = 'object' then fk->'scores' else '{}' end) t(k, v)
    where exists (select 1 from jsonb_array_elements(vis) e where e->>'id' = k);
  return s || jsonb_build_object('fk', jsonb_build_object(
    'show', fk->'show',
    'hideTot', coalesce(fk->'hideTot', 'false'),
    'wait', jsonb_array_length(ev) - jsonb_array_length(vis),
    'events', vis,
    'scores', sc,
    'adj', case when fk->>'hideTot' = 'true' then '[]' else coalesce(fk->'adj', '[]') end));
end $$;
revoke all on function public.svanen_public(jsonb) from public, anon, authenticated;

-- Enda vägen att läsa läget. Ledningens kod ger allt, funktionärernas kod och ingen kod ger svanen_public.
create or replace function public.svanen_read(p_pin text default null) returns jsonb
language plpgsql stable security definer set search_path to '' as $$
declare cur public.svanen_state%rowtype; r text;
begin
  if p_pin is not null then
    r := case when public.svanen_check(p_pin) then 'admin' when public.svanen_staff_check(p_pin) then 'staff' end;
    if r is null then raise exception 'fel kod' using errcode = '28000'; end if;
  end if;
  select * into cur from public.svanen_state where id = 'main';
  return jsonb_build_object('role', r, 'updated_at', cur.updated_at,
    'state', case when r = 'admin' then cur.state else public.svanen_public(cur.state) end);
end $$;
revoke all on function public.svanen_read(text) from public;
grant execute on function public.svanen_read(text) to anon, authenticated;

-- Som förut, men svaret till en funktionär går genom svanen_public.
create or replace function public.svanen_save_staff(p_pin text, p_state jsonb, p_base timestamptz) returns jsonb
language plpgsql security definer set search_path to '' as $$
declare cur public.svanen_state%rowtype; t timestamptz; r jsonb; v jsonb;
begin
  if not public.svanen_staff_check(p_pin) then raise exception 'fel kod' using errcode = '28000'; end if;
  if p_state is null or jsonb_typeof(p_state) <> 'object' then raise exception 'ogiltigt'; end if;
  if octet_length(p_state::text) > 1000000 then raise exception 'för stort'; end if;
  select * into cur from public.svanen_state where id = 'main' for update;
  if not found then raise exception 'ingen turnering'; end if;
  if p_base is distinct from cur.updated_at then
    return jsonb_build_object('ok', false, 'at', cur.updated_at, 'state', public.svanen_public(cur.state));
  end if;
  r := public.svanen_staff_apply(cur.state, p_state);
  t := greatest(clock_timestamp(), cur.updated_at + interval '1 millisecond');
  update public.svanen_state set state = r, updated_at = t where id = 'main';
  v := public.svanen_public(r);
  if v = p_state then return jsonb_build_object('ok', true, 'at', t); end if;
  return jsonb_build_object('ok', true, 'at', t, 'state', v);
end $$;

-- Femkampen ger en enda notis: när ledningen har visat den och det finns ett synligt resultat.
create or replace function public.svanen_push_keys(s jsonb) returns table(key text, data jsonb)
language sql immutable set search_path to '' as $$
  with m as (select x from jsonb_array_elements(case when jsonb_typeof(s->'matches')='array' then s->'matches' else '[]' end) x),
  e as (select m.x->>'id' mid, v from m, jsonb_array_elements(case when jsonb_typeof(m.x->'events')='array' then m.x->'events' else '[]' end) v)
  select 'start:'||(x->>'id'), jsonb_build_object('m', x->>'id') from m where x->>'status'='live'
  union all select 'end:'||(x->>'id'), jsonb_build_object('m', x->>'id') from m where x->>'status'='done'
  union all select (v->>'type')||':'||(v->>'id'), jsonb_build_object('m', mid, 'e', v->>'id', 't', v->'t') from e where v->>'type' in ('goal','pen')
  union all select 'jager:'||(s->'jagerLive'->>'t'), jsonb_build_object('p', s->'jagerLive'->>'player') where s->'jagerLive'->>'t' is not null
  union all select 'fk:'||(s->'fk'->>'show'), '{}'::jsonb
    where jsonb_typeof(s->'fk'->'show') = 'number'
      and exists (select 1 from jsonb_each(public.svanen_public(s)->'fk'->'scores') g(k, v), jsonb_each_text(g.v) r(t, p) where coalesce(r.p, '') <> '');
$$;
