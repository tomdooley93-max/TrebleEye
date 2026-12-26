-- Trafikvyn: enheter per dag och tvåtimmarspass (svensk tid), senaste 14 dagarna.
-- Lägger till nyckeln "hours" i svanen_stats. Övriga nycklar är oförändrade.
CREATE OR REPLACE FUNCTION public.svanen_stats(p_code text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare r jsonb; tz text := 'Europe/Stockholm';
begin
  if not public.svanen_owner_check(p_code) then raise exception 'fel kod' using errcode='28000'; end if;
  select jsonb_build_object(
    'first', (select min(at) from svanen_visits_counted),
    'total', (select count(*) from svanen_visits_counted),
    'devices', (select count(distinct dev) from svanen_visits_counted),
    'today', (select count(distinct dev) from svanen_visits_counted where (at at time zone tz)::date = (now() at time zone tz)::date),
    'now', (select count(distinct dev) from svanen_visits_counted where at > now()-interval '15 minutes'),
    'pwa', (select count(distinct dev) from svanen_visits_counted where pwa),
    'days', coalesce((select jsonb_agg(d order by d->>'d') from (
        select jsonb_build_object('d',(at at time zone tz)::date,'v',count(*),'u',count(distinct dev)) d
        from svanen_visits_counted where at > now()-interval '30 days' group by (at at time zone tz)::date) x),'[]'),
    'hours', coalesce((select jsonb_agg(jsonb_build_object('d',d,'h',h,'u',u) order by d,h) from (
        select (at at time zone tz)::date d, (extract(hour from at at time zone tz)::int/2)*2 h, count(distinct dev) u
        from svanen_visits_counted where (at at time zone tz)::date > (now() at time zone tz)::date - 14 group by 1,2) x),'[]'),
    'pages', coalesce((select jsonb_object_agg(page,n) from (select page,count(distinct dev) n from svanen_visits_counted group by page) x),'{}'),
    'tabs', coalesce((select jsonb_object_agg(tab,n) from (select tab,count(*) n from svanen_visits_counted where tab is not null group by tab) x),'{}'),
    'os', coalesce((select jsonb_object_agg(os,n) from (select os,count(distinct dev) n from svanen_visits_counted group by os) x),'{}')
  ) into r;
  return r;
end $function$;
