begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, pg_catalog;
select no_plan();

-- Keep the scheduled job out while advancing this transaction's synthetic clock.
select app_private.lock_admission();
update app_private.match_clock set last_completed_at=null;

create temporary table held_games (
  label text primary key,
  id uuid not null,
  base_time timestamptz not null,
  evidence uuid
);

create function pg_temp.setup_match(started_at timestamptz) returns uuid
language plpgsql as $$
declare
  first_player uuid := gen_random_uuid();
  second_player uuid := gen_random_uuid();
  target uuid;
begin
  insert into app_private.accounts(id,public_user_id,registered_at)
  values (first_player,first_player::text,started_at),(second_player,second_player::text,started_at);
  target := app_private.start_setup('room',null,first_player,second_player,started_at,true);
  insert into app_private.active_participations(account_id,role,match_id,joined_at)
  values (first_player,'player',target,started_at),(second_player,'player',target,started_at);
  return target;
end
$$;

insert into held_games(label,id,base_time)
select label,pg_temp.setup_match(started_at),started_at
from (values ('first','2026-12-08 00:00+00'::timestamptz),('second','2026-12-08 00:00:30+00')) starts(label,started_at);

-- The first phase spans seconds 0–60 and the second spans 30–90.
insert into app_private.api_probe_runs(nonce,request_id,sent_at,verified_at,responded_at,outcome)
select gen_random_uuid(),request_id,base_time+sent*interval '1 second',
  base_time+verified*interval '1 second',base_time+responded*interval '1 second',outcome
from held_games cross join (values
  (-1,-11,null,null,'missing'::app_private.probe_outcome),
  (-2,-10,null,0,'failed'),
  (-3,6,null,7,'failed'),
  (-4,35,36,37,'succeeded'),
  (-5,75,null,76,'failed'),
  (-6,83,84,85,'succeeded'),
  (-7,95,96,97,'succeeded'),
  (-8,240,241,242,'succeeded'),
  (-9,15,16,17,'succeeded'),
  (-10,92,93,93,'succeeded'),
  (-11,-12,null,1,'failed')
) probes(request_id,sent,verified,responded,outcome)
where label='first';

select is(app_private.inspect_match_deadline(m,g.base_time+interval '10 seconds')::text,'ok',
  'DB-42 an early API failure allows a valid pre-deadline action')
from held_games g join app_private.matches m using (id) where g.label='first';
select is(app_private.inspect_match_deadline(m,g.base_time+interval '63 seconds')::text,'unavailable',
  'DB-40 explicit failure prevents deadline finalization at the first late inspection')
from held_games g join app_private.matches m using (id) where g.label='second';
update held_games g set evidence=i.incident_id from app_private.match_incidents i where i.match_id=g.id;

select app_private.maintain_match_clock('2026-12-08 00:05:00+00');
select is((select array_agg(request_id order by request_id desc) from app_private.api_probe_runs),
  array[-2,-3,-4,-5,-6,-8,-9,-10,-11]::bigint[],
  'DB-40 DB-41 long holds retain relevant successful and failed observations, including a probe overlapping phase start');
select ok(m.state='setup' and m.deadline_at=g.base_time+interval '60 seconds'
  and i.incident_id=g.evidence and i.confirmed_through is null and i.kind='api_failure',
  'DB-43 healthy API samples leave the same incident and deadline in '||g.label)
from held_games g join app_private.matches m using (id) join app_private.match_incidents i on i.match_id=g.id;

select is(app_private.manage_match('resume',id,'setup',0,base_time,evidence,
  '2026-12-08 00:05:01+00','2026-12-08 00:05:01+00')->>'reason','ok',
  'DB-43 verified resume resolves the first incident') from held_games where label='first';
select is(m.ended_at,g.base_time+interval '60 seconds',
  'DB-43 resumed timeout uses the original deadline')
from held_games g join app_private.matches m using (id) where g.label='first';

select app_private.maintain_match_clock('2026-12-08 00:05:02+00');
select is((select array_agg(request_id order by request_id desc) from app_private.api_probe_runs),
  array[-4,-5,-6,-8,-10]::bigint[],
  'DB-43 cleanup drops the resolved-only observations while retaining evidence shared with the second incident');

select is(app_private.manage_match('void',id,'setup',0,base_time,evidence,null,
  '2026-12-08 00:05:03+00')->>'reason','ok',
  'DB-43 second incident can be resolved by voiding its match') from held_games where label='second';
select app_private.maintain_match_clock('2026-12-08 00:05:04+00');
select is((select array_agg(request_id order by request_id desc) from app_private.api_probe_runs),
  array[-8]::bigint[],
  'DB-43 a terminal match stops retaining old observations even when its incident row remains');

insert into held_games(label,id,base_time)
values ('advanced',pg_temp.setup_match('2026-12-08 00:10:00+00'),'2026-12-08 00:10:00+00');
insert into app_private.api_probe_runs(nonce,request_id,sent_at,responded_at,outcome)
select gen_random_uuid(),-12,base_time+interval '5 seconds',base_time+interval '6 seconds','failed'
from held_games where label='advanced';
update app_private.match_clock set last_completed_at=null;
select is(app_private.inspect_match_deadline(m,g.base_time+interval '10 seconds')::text,'ok',
  'DB-42 the automatic incident permits setup to continue')
from held_games g join app_private.matches m using (id) where g.label='advanced';
select is(app_private.apply_match_command(m,1::smallint,'set_secret','012',null,
  g.base_time+interval '48 seconds',g.base_time+interval '48 seconds')::text,'ok',
  'DB-42 first confirmation during the held setup succeeds')
from held_games g join app_private.matches m using (id) where g.label='advanced';
select is(app_private.apply_match_command(m,2::smallint,'set_secret','427',null,
  g.base_time+interval '50 seconds',g.base_time+interval '50 seconds')::text,'ok',
  'DB-42 second confirmation replaces the setup phase')
from held_games g join app_private.matches m using (id) where g.label='advanced';
select app_private.maintain_match_clock('2026-12-08 00:14:00+00');
select ok(m.state='playing'
  and exists (select from app_private.match_incidents where match_id=m.id and turn_no=0)
  and not exists (select from app_private.api_probe_runs where request_id=-12),
  'DB-42 a superseded incident releases observations outside the current phase')
from held_games g join app_private.matches m using (id) where g.label='advanced';

select * from finish();
rollback;
