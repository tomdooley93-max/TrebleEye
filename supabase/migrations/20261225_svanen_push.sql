-- Valbara pushnotiser för Svanen Hockey Games.
-- svanen_state ändras -> triggern lägger nya händelser i kö -> edge-funktionen svanen-push skickar.

create table if not exists public.svanen_push_subs (
  endpoint text primary key,
  p256dh text not null,
  auth text not null,
  kinds text[] not null default '{}',
  gone boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create table if not exists public.svanen_push_events (
  key text primary key,          -- t.ex. goal:<händelse-id>; samma händelse kan aldrig köas två gånger
  data jsonb not null default '{}',
  target text,                   -- bara till den här prenumerationen (bekräftelsen när man slår på notiser)
  created_at timestamptz not null default now(),
  claimed_at timestamptz,
  result jsonb
);
alter table public.svanen_push_subs enable row level security;
alter table public.svanen_push_events enable row level security;
revoke all on public.svanen_push_subs, public.svanen_push_events from anon, authenticated;

do $$ begin
  if not exists (select 1 from vault.secrets where name = 'svanen_push_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(24), 'hex'), 'svanen_push_secret');
  end if;
end $$;

-- Hemligheter för edge-funktionen, bara svanen-namn och bara service_role
create or replace function public.svanen_secret_get(p_name text) returns text
language sql security definer set search_path to '' as $$
  select decrypted_secret from vault.decrypted_secrets where name = p_name and p_name like 'svanen\_%' limit 1;
$$;
create or replace function public.svanen_secret_set(p_name text, p_value text) returns void
language plpgsql security definer set search_path to '' as $$
begin
  if p_name not like 'svanen\_%' then raise exception 'otillåtet namn'; end if;
  if exists (select 1 from vault.secrets where name = p_name) then return; end if;
  perform vault.create_secret(p_value, p_name);
end $$;

-- Alla händelser som ett läge innehåller. Skillnaden mellan två lägen är det som är nytt.
create or replace function public.svanen_push_keys(s jsonb) returns table(key text, data jsonb)
language sql immutable set search_path to '' as $$
  with m as (select x from jsonb_array_elements(case when jsonb_typeof(s->'matches')='array' then s->'matches' else '[]' end) x),
  e as (select m.x->>'id' mid, v from m, jsonb_array_elements(case when jsonb_typeof(m.x->'events')='array' then m.x->'events' else '[]' end) v)
  select 'start:'||(x->>'id'), jsonb_build_object('m', x->>'id') from m where x->>'status'='live'
  union all select 'end:'||(x->>'id'), jsonb_build_object('m', x->>'id') from m where x->>'status'='done'
  union all select (v->>'type')||':'||(v->>'id'), jsonb_build_object('m', mid, 'e', v->>'id', 't', v->'t') from e where v->>'type' in ('goal','pen')
  union all select 'jager:'||(s->'jagerLive'->>'t'), jsonb_build_object('p', s->'jagerLive'->>'player') where s->'jagerLive'->>'t' is not null
  -- en gren räknas som klar när den är publicerad och alla lag har resultat
  union all select 'fk:'||(g->>'id'), jsonb_build_object('g', g->>'id')
    from jsonb_array_elements(case when jsonb_typeof(s->'fk'->'events')='array' then s->'fk'->'events' else '[]' end) g
    where coalesce(g->>'pub','true') <> 'false' and jsonb_array_length(s->'teams') > 0
      and not exists (select 1 from jsonb_array_elements(s->'teams') t where coalesce(s->'fk'->'scores'->(g->>'id')->>(t->>'id'),'')='');
$$;

create or replace function public.svanen_push_kick() returns void
language sql security definer set search_path to '' as $$
  select net.http_post(
    url := 'https://mmqduehygpwjsgiglsrj.supabase.co/functions/v1/svanen-push',
    headers := jsonb_build_object('content-type','application/json',
      'x-svanen-secret',(select decrypted_secret from vault.decrypted_secrets where name='svanen_push_secret')),
    body := '{}'::jsonb);
$$;

create or replace function public.svanen_push_diff() returns trigger
language plpgsql security definer set search_path to '' as $$
declare n int;
begin
  -- En notis får aldrig stoppa att resultatet sparas
  begin
    with fresh as (
      select k.key, k.data from public.svanen_push_keys(new.state) k
      where k.key not in (select o.key from public.svanen_push_keys(old.state) o)
        -- mål som kommer in långt i efterhand (enheten var utan nät, säkerhetskopia) är inga nyheter
        and (k.data->>'t' is null or (k.data->>'t')::numeric > extract(epoch from now())*1000 - 600000)
    )
    insert into public.svanen_push_events(key, data)
    select key, data from fresh where (select count(*) from fresh) <= 8
    on conflict do nothing;
    get diagnostics n = row_count;
    if n > 0 and exists (select 1 from public.svanen_push_subs where not gone and kinds <> '{}') then
      perform public.svanen_push_kick();
    end if;
  exception when others then
    raise warning 'svanen_push_diff: %', sqlerrm;
  end;
  return null;
end $$;

create or replace trigger svanen_push_diff after update on public.svanen_state
for each row when (old.state is distinct from new.state) execute function public.svanen_push_diff();

-- Edge-funktionen hämtar händelser som är minst 8 s gamla, så att "Ångra" (5 s) hinner före
create or replace function public.svanen_push_claim() returns setof public.svanen_push_events
language sql security definer set search_path to '' as $$
  update public.svanen_push_events set claimed_at = now()
  where claimed_at is null and created_at < now() - interval '7.5 seconds' and created_at > now() - interval '10 minutes'
  returning *;
$$;

-- Publiken sparar sina val. Tom lista stänger av.
create or replace function public.svanen_push_set(p_endpoint text, p_p256dh text, p_auth text, p_kinds text[]) returns text[]
language plpgsql security definer set search_path to '' as $$
declare k text[]; first boolean;
begin
  -- bara riktiga pushtjänster (Apple, Google, Mozilla, Microsoft)
  if p_endpoint is null or length(p_endpoint) > 1000 or p_endpoint !~
    '^https://(web\.push\.apple\.com|fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|[a-z0-9-]+\.notify\.windows\.com)/' then
    raise exception 'okänd pushtjänst'; end if;
  if p_p256dh !~ '^[A-Za-z0-9_=-]{80,100}$' or p_auth !~ '^[A-Za-z0-9_=-]{16,40}$' then raise exception 'ogiltig nyckel'; end if;
  select coalesce(array_agg(distinct x), '{}') into k from unnest(p_kinds) x
    where x in ('goal','next','start','end','pen','jager','fk');
  if (select count(*) from public.svanen_push_subs) > 2000
     and not exists (select 1 from public.svanen_push_subs where endpoint = p_endpoint) then raise exception 'fullt'; end if;
  insert into public.svanen_push_subs(endpoint, p256dh, auth, kinds) values (p_endpoint, p_p256dh, p_auth, k)
  on conflict (endpoint) do update set p256dh = excluded.p256dh, auth = excluded.auth, kinds = excluded.kinds, gone = false, updated_at = now();
  if k <> '{}' then
    insert into public.svanen_push_events(key, target, created_at) values ('hej:'||md5(p_endpoint), p_endpoint, now() - interval '9 seconds')
    on conflict do nothing returning true into first;
    if first then perform public.svanen_push_kick(); end if;
  end if;
  return k;
end $$;

revoke execute on function public.svanen_secret_get(text), public.svanen_secret_set(text,text), public.svanen_push_keys(jsonb),
  public.svanen_push_kick(), public.svanen_push_diff(), public.svanen_push_claim() from public, anon, authenticated;
grant execute on function public.svanen_secret_get(text), public.svanen_secret_set(text,text), public.svanen_push_claim() to service_role;
revoke execute on function public.svanen_push_set(text,text,text,text[]) from public;
grant execute on function public.svanen_push_set(text,text,text,text[]) to anon, authenticated;
