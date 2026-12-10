begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, pg_catalog;
select no_plan();

create temp table fixture as select '2026-12-06 11:00+00'::timestamptz as start_at,
  gen_random_uuid() as player_a,gen_random_uuid() as player_b;
insert into app_private.accounts (id,public_user_id,registered_at)
select player_a,player_a::text,start_at from fixture
union all select player_b,player_b::text,start_at from fixture;
alter table fixture add column match_id uuid;
update fixture set match_id=app_private.start_setup('room',null,player_a,player_b,start_at,true);
insert into app_private.active_participations(account_id,role,match_id,joined_at)
select player_a,'player'::app_private.participation_role,match_id,start_at from fixture union all
select player_b,'player'::app_private.participation_role,match_id,start_at from fixture;

-- The last pre-deadline observation is at +55 s. At +60 s the response is pending.
insert into app_private.api_probe_runs (nonce,request_id,sent_at,verified_at,outcome)
select gen_random_uuid(),-n,start_at+(n-1)*interval '1 second',start_at+n*interval '1 second','succeeded'
from fixture,generate_series(5,55,5) n;
insert into app_private.api_probe_runs(nonce,request_id,sent_at)
select gen_random_uuid(),-60,start_at+interval '59 seconds' from fixture;
select is(app_private.inspect_match_deadline(m,start_at+interval '60 seconds')::text,'unavailable',
  'DB-40 exact deadline waits for the first post-deadline success') from fixture join app_private.matches m on m.id=match_id;
select is((select count(*) from app_private.match_incidents),0::bigint,'DB-40 pending reply is not an incident');
update app_private.api_probe_runs set verified_at=sent_at+interval '6 seconds',outcome='succeeded' where request_id=-60;
select is(app_private.inspect_match_deadline(m,start_at+interval '65 seconds')::text,'expired',
  'DB-40 ten seconds exactly between successes permits timeout') from fixture join app_private.matches m on m.id=match_id;
select is(m.ended_at,start_at+interval '60 seconds','DB-40 timeout uses original deadline')
from fixture join app_private.matches m on m.id=match_id;

-- One-use verification is tested before the HTTP response is reconciled.
insert into app_private.api_probe_runs(nonce,request_id,sent_at)
values ('c456b2a4-9cc9-4c11-9a82-88f51a4ca62f',-1,clock_timestamp());
create temp table verification(label text, accepted boolean);
grant insert on verification to anon;
set local role anon;
insert into verification values ('consumed',api.api_probe('c456b2a4-9cc9-4c11-9a82-88f51a4ca62f'));
insert into verification values ('reused',api.api_probe('c456b2a4-9cc9-4c11-9a82-88f51a4ca62f'));
insert into verification values ('invalid',api.api_probe('invalid'));
reset role;
select ok(accepted,'DB-40 dedicated API probe consumes its token') from verification where label='consumed';
select ok(not accepted,'DB-40 repeating a probe token cannot be accepted again') from verification where label='reused';
select ok(not accepted,'DB-40 malformed probe token fails') from verification where label='invalid';
insert into app_private.api_probe_runs(nonce,request_id,sent_at)
values ('535b8b5d-7f62-4b12-9221-525f08f7ed33',-2,clock_timestamp()-interval '11 seconds'),
  ('9c8e64fd-69a3-44ae-a252-9f6557511a5d',-3,clock_timestamp()+interval '10 seconds');
set local role anon;
insert into verification values ('expired',api.api_probe('535b8b5d-7f62-4b12-9221-525f08f7ed33'));
insert into verification values ('future',api.api_probe('9c8e64fd-69a3-44ae-a252-9f6557511a5d'));
reset role;
select ok(not accepted,'DB-40 probe denies '||label||' verification time')
from verification where label in ('expired','future');
select ok(not has_function_privilege('authenticated','app_private.collect_probe_results(timestamptz)','EXECUTE')
  and not has_table_privilege('anon','app_private.api_probe_runs','SELECT'),
  'DB-09 probe exposes only its narrow API');
create function pg_temp.game(phase_at timestamptz, mode app_private.match_mode default 'room')
returns uuid language plpgsql as $$
declare
  a uuid := gen_random_uuid();
  b uuid := gen_random_uuid();
  target uuid;
begin
  insert into auth.users(id,is_anonymous) values(a,true),(b,true);
  insert into app_private.accounts(id,public_user_id,registered_at) values(a,a::text,phase_at),(b,b::text,phase_at);
  insert into app_private.auth_bindings(auth_user_id,account_id) values(a,a),(b,b);
  target := app_private.start_setup(mode,null,a,b,phase_at,true);
  insert into app_private.active_participations(account_id,role,match_id,joined_at)
  values(a,'player',target,phase_at),(b,'player',target,phase_at);
  return target;
end
$$;

create function pg_temp.edit_match(
  target uuid, actor_slot integer, action app_private.match_command, received_at timestamptz, digits text default null,
  turn integer default null
) returns jsonb language plpgsql as $$
begin
  perform set_config('request.jwt.claims',jsonb_build_object(
    'sub',account_id,'role','authenticated','is_anonymous',true)::text,true)
  from app_private.match_players where match_id=target and slot=actor_slot;
  return app_private.play_match(action,1,gen_random_uuid(),target,digits,turn,received_at,received_at);
end
$$;

-- pg_net's created value is the worker transaction start, before the RPC write.
delete from app_private.api_probe_runs;
insert into app_private.api_probe_runs(nonce,request_id,sent_at,verified_at)
select gen_random_uuid(),-n,start_at,case when n<>1 then start_at+interval '2 seconds' end
from fixture,generate_series(1,7) n;
insert into net._http_response (id,status_code,content,timed_out,error_msg,created)
select -n,case when n=3 then 503 else 200 end, case when n=4 then 'false' else 'true' end,
  n=5,null,start_at+(case when n=7 then -1 else 1 end)*interval '1 second'
from fixture,generate_series(1,7) n where n<>6;
select app_private.collect_probe_results(start_at+interval '10 seconds') from fixture;
select is((select array_agg(outcome::text order by request_id desc) from app_private.api_probe_runs),
  array['failed','succeeded','failed','failed','failed','pending','failed'],
  'DB-40 reconcile only successful responses with valid verified writes, exact ten seconds still pending');
select app_private.collect_probe_results(start_at+interval '10.001 seconds') from fixture;
select is((select outcome::text from app_private.api_probe_runs where request_id=-6),'missing',
  'DB-41 no response after ten seconds fails even when Cron can run');

create function pg_temp.health_gap(shift_ms integer, explicit_failure boolean) returns text[]
language plpgsql as $$
declare
  start_at timestamptz := '2026-12-07 00:00+00';
  target uuid := pg_temp.game(start_at);
  game app_private.matches;
  result api.reason_code;
begin
  delete from app_private.api_probe_runs;
  update app_private.match_clock set last_completed_at=start_at+interval '59 seconds';
  insert into app_private.api_probe_runs(nonce,request_id,sent_at,verified_at,outcome)
  select gen_random_uuid(),-n,start_at+(n-1)*interval '1 second',
    start_at+n*interval '1 second','succeeded' from generate_series(5,50,5) n;
  insert into app_private.api_probe_runs(nonce,request_id,sent_at,verified_at,outcome)
  values (gen_random_uuid(),-99,start_at+interval '58 seconds',start_at+interval '60 seconds'
    +shift_ms*interval '1 millisecond','succeeded');
  if explicit_failure then
    insert into app_private.api_probe_runs(nonce,request_id,sent_at,responded_at,outcome)
    values (gen_random_uuid(),-98,start_at+interval '51 seconds',start_at+interval '52 seconds','failed');
  end if;
  select * into game from app_private.matches where id=target;
  result := app_private.inspect_match_deadline(game,start_at+interval '61 seconds',start_at+interval '61 seconds');
  return array[result::text,(select state::text from app_private.matches where id=target),
    (select kind::text from app_private.match_incidents where match_id=target),
    (select count(*)::text from app_private.active_participations where match_id=target),
    (select count(*)::text from app_private.match_settlements where match_id=target)];
end
$$;
select is(pg_temp.health_gap(1,false),array['unavailable','setup','api_gap','2','0'],
  'DB-40 a gap 1 ms above ten seconds stays on hold even after the API is healthy');
select is(pg_temp.health_gap(0,true),array['unavailable','setup','api_failure','2','0'],
  'DB-40 an explicit failure blocks normal expiry despite continuous successful samples');

create function pg_temp.cron_gap(offset_ms integer) returns text[]
language plpgsql as $$
declare
  start_at timestamptz := '2026-12-07 01:00+00';
  target uuid := pg_temp.game(start_at);
  tick_at timestamptz := start_at+interval '60 seconds'+offset_ms*interval '1 millisecond';
begin
  delete from app_private.api_probe_runs;
  update app_private.match_clock set last_completed_at=start_at;
  insert into app_private.api_probe_runs(nonce,request_id,sent_at,verified_at,outcome)
  select gen_random_uuid(),-n,start_at+(n-1)*interval '1 second',
    start_at+n*interval '1 second','succeeded' from generate_series(5,60,5) n;
  perform app_private.maintain_match_clock(tick_at);
  return array[(select state::text from app_private.matches where id=target),
    (select kind::text from app_private.match_incidents where match_id=target)];
end
$$;
select is(pg_temp.cron_gap(offset_ms),case when offset_ms<0 then array['setup',null]
  else array['setup','cron_gap'] end, 'DB-41 Cron interruption boundary '||offset_ms||' ms')
from (values (-1),(0),(1)) endpoints(offset_ms);

create function pg_temp.unconnected_timeout() returns text[]
language plpgsql as $$
declare
  start_at timestamptz := '2026-12-07 03:00+00';
  target uuid := pg_temp.game(start_at,'random');
begin
  delete from app_private.api_probe_runs;
  update app_private.match_clock set last_completed_at=null;
  perform pg_temp.edit_match(target,1,'set_secret',start_at+interval '1 second','012');
  perform pg_temp.edit_match(target,2,'set_secret',start_at+interval '2 seconds','427');
  update app_private.match_clock set last_completed_at=start_at+interval '90 seconds';
  insert into app_private.api_probe_runs(nonce,request_id,sent_at,verified_at,outcome)
  select gen_random_uuid(),-n,start_at+(n+1)*interval '1 second',
    start_at+(n+2)*interval '1 second','succeeded' from generate_series(5,90,5) n;
  perform app_private.maintain_match_clock(start_at+interval '92 seconds');
  perform app_private.maintain_match_clock(start_at+interval '97 seconds');
  return array[(select state::text from app_private.matches where id=target),
    (select end_reason::text from app_private.matches where id=target),
    (select winner_slot::text from app_private.matches where id=target),
    (select (ended_at=start_at+interval '92 seconds')::text from app_private.matches where id=target),
    (select count(*)::text from app_private.match_settlements where match_id=target),
    (select count(*)::text from app_private.active_participations where match_id=target)];
end
$$;
select is(pg_temp.unconnected_timeout(),array['finished','turn_timeout','2','true','1','0'],
  'DB-27 Cron resolves a healthy deadline and settles once with no connections');

create function pg_temp.holding_scenario(is_playing boolean, action app_private.match_command, slot integer, offset_ms integer)
returns text[] language plpgsql as $$
declare
  base timestamptz := '2026-12-07 05:00+00';
  target uuid := pg_temp.game(base);
  game app_private.matches;
  reply jsonb;
  command_at timestamptz;
  observed jsonb;
begin
  delete from app_private.api_probe_runs;
  update app_private.match_clock set last_completed_at=null;
  if is_playing then
    perform pg_temp.edit_match(target,1,'set_secret',base+interval '1 second','012');
    perform pg_temp.edit_match(target,2,'set_secret',base+interval '2 seconds','427');
  end if;
  select * into game from app_private.matches where id=target;
  perform app_private.inspect_match_deadline(game,base+interval '20 seconds',base+interval '20 seconds');
  command_at := game.deadline_at+offset_ms*interval '1 millisecond';
  observed := app_private.participation_view((select account_id from app_private.match_players where match_id=target and match_players.slot=1),command_at);
  reply := pg_temp.edit_match(target,slot,action,command_at,
    case when action='set_secret' then '012' when action='submit_guess' then '890' end,
    case when action='submit_guess' then 1 end);
  return array[reply->>'reason',(select state::text from app_private.matches where id=target),
    (select (deadline_at=game.deadline_at)::text from app_private.matches where id=target),
    observed#>>'{participation,status}',observed#>>'{participation,changesBlocked}'];
end
$$;
select is(pg_temp.holding_scenario(is_playing,action,1,offset_ms),
  case when offset_ms>=0 then array['unavailable',case when is_playing then 'playing' else 'setup' end,'true','checking','true']
    when action='set_secret' then array['ok','setup','true','checking','false']
    when action='submit_guess' then array['ok','playing','false','checking','false']
    when action='forfeit' then array['ok','finished','true','checking','false']
    else array['ok','not_started','true','checking','false'] end,
  format('DB-42 %s during automatic hold at %s ms from deadline',action,offset_ms))
from (values (true,'submit_guess'::app_private.match_command),(true,'forfeit'),(false,'set_secret'),(false,'cancel_setup'))
  scenarios(is_playing,action)
cross join (values (-1),(0),(1)) endpoints(offset_ms);

create function pg_temp.management(remove_player boolean, invalidate boolean) returns text[]
language plpgsql as $$
declare
  base timestamptz := '2026-12-07 06:00+00';
  target uuid := pg_temp.game(base);
  evidence uuid;
  before_state jsonb;
  reply jsonb;
  blocked jsonb;
  projected jsonb;
  mismatch jsonb;
  later jsonb;
  game app_private.matches;
begin
  delete from app_private.api_probe_runs;
  update app_private.match_clock set last_completed_at=null;
  if remove_player then
    delete from app_private.active_participations where match_id=target and account_id=
      (select account_id from app_private.match_players where match_id=target and slot=2);
    before_state := pg_temp.edit_match(target,1,'set_secret',base+interval '2 seconds','012');
  else
    before_state := app_private.manage_match('hold',target,'setup',0,base,null,null,base+interval '2 seconds');
  end if;
  select incident_id into evidence from app_private.match_incidents where match_id=target;
  projected := app_private.participation_view((select account_id from app_private.match_players where match_id=target and slot=1),base+interval '3 seconds');
  blocked := pg_temp.edit_match(target,1,'set_secret',base+interval '3 seconds','012');
  mismatch := app_private.manage_match('void',target,'setup',0,base,gen_random_uuid(),null,base+interval '4 seconds');
  if invalidate then
    reply := app_private.manage_match('void',target,'setup',0,base,evidence,null,base+interval '61 seconds');
  else
    reply := app_private.manage_match('resume',target,'setup',0,base,evidence,base+interval '61 seconds',
      base+interval '61 seconds');
  end if;
  select * into game from app_private.matches where id=target;
  later := app_private.rpc_result(app_private.inspect_match_deadline(game,base+interval '62 seconds'));
  return array[before_state->>'reason',blocked->>'reason',mismatch->>'reason',reply->>'reason',
    game.state::text,game.ended_at::text,later->>'reason',
    (select count(*)::text from app_private.match_secrets s where s.match_id=target),
    (select count(*)::text from app_private.match_settlements s where s.match_id=target),
    projected#>>'{participation,status}',projected#>>'{participation,changesBlocked}'];
end
$$;
select is(pg_temp.management(false,false),
  array['ok','unavailable','stale_state','ok','not_started','2026-12-07 06:01:00+00'::timestamptz::text,'stale_state','0','0','checking','true'],
  'DB-42 DB-43 management hold stops valid setups, then confirmed resume uses original deadline');
select is(pg_temp.management(false,true),
  array['ok','unavailable','stale_state','ok','void','2026-12-07 06:01:01+00'::timestamptz::text,'stale_state','0','0','checking','true'],
  'DB-43 management void wins over later normal deadline');
select is(pg_temp.management(true,false),
  array['unavailable','unavailable','stale_state','unavailable','setup',null,'unavailable','0','0','checking','true'],
  'DB-42 DB-43 DB inconsistency rolls back mutation and cannot resume while uncorrected');

select is(app_private.manage_match('void',f.match_id,'setup',0,f.start_at,gen_random_uuid(),null,
  f.start_at+interval '70 seconds')->>'reason','stale_state','DB-43 normal timeout wins over later management')
from fixture f;

create function pg_temp.wait_expires_under_hold() returns boolean language plpgsql as $$
declare
  base timestamptz := '2026-12-07 10:00+00';
  target uuid := pg_temp.game(base);
  waiter uuid := gen_random_uuid();
  wait_id uuid;
begin
  insert into app_private.accounts(id) values(waiter);
  insert into app_private.random_waits(account_id,expires_at) values(waiter,base+interval '5 seconds') returning id into wait_id;
  perform app_private.acquire_participation(waiter,'player',null,wait_id,null,base);
  perform app_private.manage_match('hold',target,'setup',0,base,null,null,base+interval '1 second');
  perform app_private.maintain_match_clock(base+interval '6 seconds');
  return exists (select from app_private.wait_notices where account_id=waiter and reason='expired')
    and not exists (select from app_private.active_participations where account_id=waiter)
    and (select state='setup' and deadline_at=base+interval '60 seconds' from app_private.matches where id=target);
end
$$;
select ok(pg_temp.wait_expires_under_hold(),'DB-42 waiting timeouts still execute with a held match');

create function pg_temp.resume_automatic_hold() returns text[]
language plpgsql as $$
declare
  base timestamptz := '2026-12-07 11:00+00';
  target uuid := pg_temp.game(base);
  evidence uuid;
  results text[];
  game app_private.matches;
begin
  delete from app_private.api_probe_runs;
  update app_private.match_clock set last_completed_at=null;
  select * into game from app_private.matches where id=target;
  results := array[app_private.inspect_match_deadline(game,base+interval '60 seconds')::text];
  select incident_id into evidence from app_private.match_incidents where match_id=target;
  insert into app_private.api_probe_runs(nonce,request_id,sent_at,verified_at,outcome)
  values(gen_random_uuid(),-990,base+interval '64 seconds',base+interval '65 seconds','succeeded');
  results := results || app_private.inspect_match_deadline(game,base+interval '65 seconds')::text;
  results := results || (app_private.manage_match('resume',target,'setup',1,base,evidence,
    base+interval '65 seconds',base+interval '65 seconds')->>'reason');
  results := results || (app_private.manage_match('resume',target,'setup',0,base,evidence,
    base+interval '65 seconds',base+interval '65 seconds')->>'reason');
  results := results || (select (ended_at=base+interval '60 seconds')::text from app_private.matches where id=target);
  return results;
end
$$;
select is(pg_temp.resume_automatic_hold(),array['unavailable','unavailable','stale_state','ok','true'],
  'DB-43 recovered API alone cannot clear the past gap, verified phase evidence resolves original clock');

create function pg_temp.inconsistent_settlement() returns text[]
language plpgsql as $$
declare
  base timestamptz := '2026-12-07 12:00+00';
  target uuid := pg_temp.game(base,'random');
  result jsonb;
begin
  delete from app_private.api_probe_runs;
  update app_private.match_clock set last_completed_at=null;
  perform pg_temp.edit_match(target,1,'set_secret',base+interval '1 second','012');
  perform pg_temp.edit_match(target,2,'set_secret',base+interval '2 seconds','427');
  perform pg_temp.edit_match(target,1,'submit_guess',base+interval '3 seconds','890',1);
  update app_private.match_players set rating=rating+1 where match_id=target and slot=2;
  result := pg_temp.edit_match(target,2,'submit_guess',base+interval '4 seconds','012',2);
  return array[result->>'reason',(select state::text from app_private.matches where id=target),
    (select kind::text from app_private.match_incidents where match_id=target),
    (select count(*)::text from app_private.guesses where match_id=target),
    (select count(*)::text from app_private.command_receipts where match_id=target and operation_kind='submit_guess'),
    (select count(*)::text from app_private.active_participations where match_id=target),
    (select count(*)::text from app_private.match_settlements where match_id=target)];
end
$$;
select is(pg_temp.inconsistent_settlement(),array['unavailable','playing','inconsistent','1','1','2','0'],
  'DB-42 DB-46 inconsistent starting rating rolls back the new guess and settlement before recording a hold');

select * from finish();
rollback;
