begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, pg_catalog;
select no_plan();

select is((select count(*) from generate_series(0,999) n
  where app_private.rpc_digits(to_jsonb(lpad(n::text,3,'0')))),720::bigint,'DB-20 exactly 720 legal numbers');
select ok(not app_private.rpc_digits(input), 'DB-20 disallow invalid number input ' || kind)
from (values ('short','"01"'::jsonb),('long','"0123"'),('repeat','"001"'),('empty','""'),
  ('null','null'),('wide','"０１２"'),('space','"012 "'),('numeric','123')) inputs(kind,input);
select is(array[hits,blows],array[expected_hits,expected_blows],
  'DB-21 approved judgement example ' || example)
from (values (1,'427','123',1,0),(2,'427','742',0,3),(3,'427','479',1,1),
  (4,'427','890',0,0),(5,'427','427',3,0),(6,'012','021',1,2)) samples(example,secret,guess,expected_hits,expected_blows)
cross join lateral app_private.judge_guess(secret,guess);

create function pg_temp.fixture(mode app_private.match_mode, at_time timestamptz)
returns uuid language plpgsql as $$
declare
  a uuid := gen_random_uuid();
  b uuid := gen_random_uuid();
  target uuid;
begin
  insert into auth.users (id,is_anonymous) values (a,true),(b,true);
  insert into app_private.accounts (id,public_user_id,registered_at) values (a,a::text,at_time),(b,b::text,at_time);
  insert into app_private.auth_bindings(auth_user_id,account_id) values (a,a),(b,b);
  target := app_private.start_setup(mode,null,a,b,at_time,true);
  insert into app_private.active_participations (account_id,role,match_id,joined_at)
  values (a,'player',target,at_time),(b,'player',target,at_time);
  return target;
end
$$;

create function pg_temp.authenticate(target uuid, slot_no integer) returns void language sql as $$
  select set_config('request.jwt.claims',jsonb_build_object(
    'sub',account_id,'role','authenticated','is_anonymous',true)::text,true)
  from app_private.match_players where match_id=target and slot=slot_no
$$;

create function pg_temp.command(
  target uuid, slot_no integer, command app_private.match_command, at_time timestamptz,
  digits text default null, turn integer default null, operation uuid default gen_random_uuid(),
  transition_at timestamptz default null
) returns jsonb language plpgsql as $$
begin
  perform pg_temp.authenticate(target,slot_no);
  return app_private.play_match(command,1,operation,target,digits,turn,at_time,transition_at);
end
$$;

create function pg_temp.setup(target uuid, base_time timestamptz) returns void language plpgsql as $$
begin
  perform pg_temp.command(target,1,'set_secret',base_time+interval '1 second','012',null,gen_random_uuid(),base_time+interval '1 second');
  perform pg_temp.command(target,2,'set_secret',base_time+interval '2 seconds','427',null,gen_random_uuid(),base_time+interval '3 seconds');
end
$$;

create temp table games (label text primary key, id uuid not null, base_time timestamptz not null default '2026-12-06 11:00+00');
create temp table operation (op_id uuid not null);
insert into operation values (gen_random_uuid());
insert into games(label,id) values ('clock',pg_temp.fixture('room','2026-12-06 11:00+00'));
select is(pg_temp.command(id,1,'set_secret',base_time+interval '1 second','012',null,operation.op_id)->>'reason',
  'ok','DB-20 DB-22 leading zero is accepted in setup') from games,operation where label='clock';
select is(pg_temp.command(id,1,'set_secret',base_time+interval '2 seconds','987')->>'reason',
  'stale_state','DB-22 another operation cannot change a fixed secret') from games where label='clock';
select is(pg_temp.command(id,1,'set_secret',base_time+interval '3 seconds','012',null,operation.op_id)->>'reason',
  'ok','DB-29 exact secret replay is accepted') from games,operation where label='clock';
select is(pg_temp.command(id,1,'set_secret',base_time+interval '4 seconds','987',null,operation.op_id)->>'reason',
  'operation_conflict','DB-29 changed secret replay is rejected') from games,operation where label='clock';
select is(pg_temp.command(id,2,'set_secret',base_time+interval '59.999 seconds','427',null,gen_random_uuid(),
  base_time+interval '61 seconds')->>'reason','ok','DB-22 DB-23 second setup accepted before deadline even when transition is later')
from games where label='clock';
select is((m.state,m.turn_slot,m.turn_no,m.deadline_at)::text,
  ('playing',1,1,base_time+interval '151 seconds')::text,'DB-22 starts once at transition clock with 90 seconds')
from games join app_private.matches m using(id) where label='clock';
select is(pg_temp.command(id,2,'cancel_setup',base_time+interval '62 seconds')->>'reason',
  'stale_state','DB-23 old cancellation does not become a forfeit') from games where label='clock';
select is(pg_temp.command(id,2,'submit_guess',base_time+interval '63 seconds','012',1)->>'reason',
  'stale_state','DB-24 non-turn player cannot guess') from games where label='clock';
select is(pg_temp.command(id,1,'submit_guess',base_time+interval '64 seconds','123',1)->'guess',
  '{"turnNo":1,"slot":1,"attemptNo":1,"digits":"123","hits":1,"blows":0}'::jsonb,'DB-21 guess projection contains counts only')
from games where label='clock';

create function pg_temp.alternate(target uuid, base_time timestamptz) returns integer language plpgsql as $$
declare accepted integer := 0;
begin
  for n in 2..104 loop
    if pg_temp.command(target,2 - n % 2,'submit_guess',base_time + (64+n)*interval '1 second','123',n,
      gen_random_uuid(),base_time + (64+n)*interval '1 second')->>'reason' = 'ok' then
      accepted := accepted + 1;
    end if;
  end loop;
  return accepted;
end
$$;
select ok((response->>'serverTime')::timestamptz=base_time+interval '80 seconds'
  and (response->>'deadlineAt')::timestamptz=m.deadline_at,
  'DB-22 response clock can follow receipt and transition without extending the turn')
from games join app_private.matches m using(id)
join app_private.command_receipts r on r.match_id=m.id and r.guess_turn_no=1
cross join lateral (select app_private.match_command_response(m,r,base_time+interval '80 seconds') response) output
where label='clock' and r.accepted_at=base_time+interval '64 seconds';
select is(pg_temp.alternate(id,base_time),103,'DB-24 repeated digits and more than 100 legal turns') from games where label='clock';
select is((select max(attempt_no) from app_private.guesses where match_id=id and player_slot=2),52,
  'DB-24 personal attempt number') from games where label='clock';
select is(pg_temp.command(id,1,'submit_guess',base_time+interval '169 seconds','427',105,operation.op_id,
  base_time+interval '170 seconds')->>'reason','operation_conflict','DB-29 rejects operation ID used for setting')
from games,operation where label='clock';

insert into games(label,id) values ('draw',pg_temp.fixture('random','2026-12-06 11:00+00'));
select pg_temp.setup(id,base_time) from games where label='draw';
select is(pg_temp.command(id,1,'submit_guess',base_time+interval '4 seconds','427',1,
  gen_random_uuid(),base_time+interval '5 seconds')->>'reason','ok','DB-25 first player solve grants final turn')
from games where label='draw';
select ok(m.final_turn and m.turn_slot=2 and m.deadline_at=base_time+interval '95 seconds'
  and not exists(select from app_private.match_settlements s where s.match_id=m.id),
  'DB-25 final turn clock without settlement') from games join app_private.matches m using(id) where label='draw';
select is(pg_temp.command(id,2,'submit_guess',base_time+interval '6 seconds','012',2,operation.op_id)->>'reason',
  'ok','DB-25 final turn exact solve is accepted') from games,operation where label='draw';
select is(pg_temp.command(id,2,'submit_guess',base_time+interval '7 seconds','012',2,operation.op_id)->>'reason',
  'ok','DB-29 terminal guess replay has no side effect') from games,operation where label='draw';
select is(pg_temp.command(id,2,'submit_guess',base_time+interval '8 seconds','012',1,operation.op_id)->>'reason',
  'operation_conflict','DB-29 changing the replayed turn is denied') from games,operation where label='draw';
select ok(m.end_reason='draw' and m.winner_slot is null and m.ended_at=base_time+interval '6 seconds'
  and not exists (select from app_private.active_participations p where p.match_id=m.id)
  and (select count(*) from app_private.match_settlements s where s.match_id=m.id)=1,
  'DB-25 DB-45 DB-46 draw, one settlement and both slots released') from games join app_private.matches m using(id) where label='draw';

insert into games(label,id) values ('rollback',pg_temp.fixture('random','2026-12-06 11:00+00'));
select pg_temp.setup(id,base_time) from games where label='rollback';
create function pg_temp.fail_second() returns trigger language plpgsql as $$
begin
  if new.account_id::text=current_setting('test.fail_account',true) then
    raise exception using errcode='P0001', message='synthetic failure';
  end if;
  return new;
end
$$;
select set_config('test.fail_account',(select max(account_id::text) from app_private.match_players
  where match_id=(select id from games where label='rollback')),true);
create trigger fail_second before update on app_private.player_stats for each row execute function pg_temp.fail_second();
select throws_ok(format('select pg_temp.command(%L,1,%L,%L,null,null,%L)',
  id,'forfeit',base_time+interval '4 seconds',operation.op_id),'P0001','synthetic failure','DB-46 fail after first player update')
from games,operation where label='rollback';
select ok(m.state='playing' and (select count(*) from app_private.active_participations p where p.match_id=m.id)=2
  and not exists(select from app_private.match_settlements s where s.match_id=m.id)
  and not exists(select from app_private.player_stats s join app_private.match_players mp using(account_id) where mp.match_id=m.id)
  and not exists(select from app_private.command_receipts r where r.match_id=m.id and r.operation_id=o.op_id),
  'DB-46 failure rolls back result, both aggregates, receipt and releases')
from games join app_private.matches m using(id) cross join operation o where label='rollback';
drop trigger fail_second on app_private.player_stats;
select is(pg_temp.command(id,1,'forfeit',base_time+interval '5 seconds',null,null,operation.op_id)->>'reason',
  'ok','DB-46 retry succeeds atomically') from games,operation where label='rollback';
select is(pg_temp.command(id,2,'forfeit',base_time+interval '6 seconds')->>'reason',
  'stale_state','DB-28 later forfeit cannot change result') from games where label='rollback';
select is((m.end_reason,m.winner_slot,m.ended_at)::text,
  ('forfeit',2,base_time+interval '5 seconds')::text,'DB-28 first forfeit is immutable')
from games join app_private.matches m using(id) where label='rollback';

-- Use real admission before playing; both the retained receipt and the
-- original generation must become unusable after release.
create function pg_temp.new_account() returns uuid language plpgsql as $$
declare actor uuid := gen_random_uuid();
begin
  insert into auth.users(id,is_anonymous) values(actor,true);
  insert into app_private.accounts(id,public_user_id,registered_at) values(actor,actor::text,clock_timestamp());
  insert into app_private.auth_bindings(auth_user_id,account_id) values(actor,actor);
  return actor;
end
$$;

create function pg_temp.as_actor(actor uuid) returns void language sql as $$
  select set_config('request.jwt.claims',jsonb_build_object(
    'sub',actor,'role','authenticated','is_anonymous',true)::text,true)
$$;

create function pg_temp.ended_admission(mode app_private.match_mode) returns text[]
language plpgsql as $$
declare
  a uuid := pg_temp.new_account();
  b uuid := pg_temp.new_account();
  request uuid := gen_random_uuid();
  at_time timestamptz := clock_timestamp();
  code text;
  reply jsonb;
  target uuid;
  player_slot integer;
  generation integer;
  retired_generation integer;
  action app_private.admission_command;
  results text[];
begin
  perform pg_temp.as_actor(a);
  action := case mode when 'room' then 'create_room' else 'join_random' end;
  reply := app_private.admit(action,1,1,request,null,null,at_time);
  code := reply#>>'{participation,code}';
  perform pg_temp.as_actor(b);
  action := case mode when 'room' then 'join_room' else 'join_random' end;
  reply := app_private.admit(action,1,1,gen_random_uuid(),code,null,at_time);
  target := (reply#>>'{participation,matchId}')::uuid;
  select slot into player_slot from app_private.match_players where account_id=a and match_id=target;

  action := case mode when 'room' then 'create_room' else 'join_random' end;
  perform pg_temp.as_actor(a);
  results := array[app_private.admit(action,1,1,request,null,null,clock_timestamp())->>'reason'];
  select participation_generation into retired_generation from app_private.accounts where id=a;
  update app_private.admission_settings set max_participants=0;
  results := results || (pg_temp.command(target,player_slot,'set_secret',clock_timestamp(),'012')->>'reason');
  results := results || (pg_temp.command(target,3-player_slot,'set_secret',clock_timestamp(),'427')->>'reason');
  results := results || (pg_temp.command(target,player_slot,'forfeit',clock_timestamp())->>'reason');

  perform pg_temp.as_actor(a);
  results := results || (app_private.admit(action,1,1,request,null,null,clock_timestamp())->>'reason');
  results := results || (app_private.admit(action,1,1,request,null,null,at_time+interval '25 hours')->>'reason');
  perform app_private.maintain_waits_at(at_time+interval '25 hours');
  results := results || (app_private.admit(action,1,1,request,null,null,at_time+interval '25 hours')->>'reason');
  results := results || (app_private.admit(action,1,retired_generation,gen_random_uuid(),null,null,
    at_time+interval '25 hours')->>'reason');
  results := results || (not exists(select from app_private.active_participations where account_id in (a,b)))::text;
  update app_private.admission_settings set max_participants=50;
  select participation_generation into generation from app_private.accounts where id=a;
  results := results || (app_private.admit(action,1,generation,gen_random_uuid(),null,null,
    at_time+interval '25 hours')->>'reason');
  perform app_private.maintain_waits_at(at_time+interval '26 hours');
  return results;
end
$$;
select is(pg_temp.ended_admission(mode),
  array['ok','ok','ok','ok','stale_state','stale_state','stale_state','stale_state','true','ok'],
  'DB-16 DB-17 DB-18 DB-29 active replay, cap zero, terminal and expired old generations, reacquisition '||mode)
from unnest(array['room','random']::app_private.match_mode[]) mode;

create function pg_temp.healthy(start_at timestamptz, end_at timestamptz) returns void language plpgsql as $$
begin
  delete from app_private.api_probe_runs;
  update app_private.match_clock set last_completed_at=end_at-interval '1 second';
  insert into app_private.api_probe_runs (nonce,request_id,sent_at,verified_at,outcome)
  select gen_random_uuid(),-row_number() over(order by t),t-interval '1 second',t,'succeeded'
  from generate_series(start_at+interval '5 seconds',end_at+interval '5 seconds',interval '5 seconds') t;
end
$$;

create function pg_temp.deadline_case(
  mode app_private.match_mode, final_turn boolean, is_guess boolean, actor_slot integer, offset_ms integer
) returns text[] language plpgsql as $$
declare
  base timestamptz := '2026-12-06 18:00+00';
  target uuid := pg_temp.fixture(mode,base);
  game app_private.matches;
  at_time timestamptz;
  accepted jsonb;
begin
  perform pg_temp.setup(target,base);
  perform pg_temp.command(target,1,'submit_guess',base+interval '4 seconds',case when final_turn then '427' else '890' end,
    1,gen_random_uuid(),base+interval '4 seconds');
  select * into game from app_private.matches where id=target;
  perform pg_temp.healthy(game.phase_started_at,game.deadline_at);
  at_time := game.deadline_at+offset_ms*interval '1 millisecond';
  if is_guess then
    accepted := pg_temp.command(target,actor_slot,'submit_guess',at_time,'012',2);
  else
    accepted := pg_temp.command(target,actor_slot,'forfeit',at_time);
  end if;
  select * into game from app_private.matches where id=target;
  return array[accepted->>'reason',game.end_reason::text,game.winner_slot::text,
    (game.ended_at=least(at_time,game.deadline_at))::text,
    (not exists (select from app_private.active_participations p where p.match_id=target))::text,
    (select count(*)::text from app_private.match_settlements where match_id=target)];
end
$$;

select is(pg_temp.deadline_case(mode,final_turn,is_guess,actor_slot,offset_ms),
  case when offset_ms>=0 then array['expired','turn_timeout','1','true','true','1']
    when not is_guess then array['ok','forfeit',(3-actor_slot)::text,'true','true','1']
    when final_turn then array['ok','draw',null,'true','true','1']
    else array['ok','solved','2','true','true','1'] end,
  format('DB-26 DB-27 DB-45 %s final=%s guess=%s actor=%s deadline offset %s ms',mode,final_turn,is_guess,actor_slot,offset_ms))
from (values (false,false,1),(false,false,2),(false,true,2),(true,false,1),(true,false,2),(true,true,2))
  scenarios(final_turn,is_guess,actor_slot)
cross join (values (-1),(0),(1)) boundary(offset_ms)
cross join unnest(array['room','random']::app_private.match_mode[]) mode;

create function pg_temp.setup_boundary(command app_private.match_command, offset_ms integer) returns text[]
language plpgsql as $$
declare
  base timestamptz := '2026-12-06 20:00+00';
  target uuid := pg_temp.fixture('room',base);
  at_time timestamptz := base+interval '60 seconds'+offset_ms*interval '1 millisecond';
  game app_private.matches;
  reply jsonb;
begin
  perform pg_temp.command(target,1,'set_secret',base+interval '1 second','012');
  perform pg_temp.healthy(base,base+interval '60 seconds');
  reply := pg_temp.command(target,2,command,at_time,case when command='set_secret' then '427' end);
  select * into game from app_private.matches where id=target;
  return array[reply->>'reason',game.state::text,game.end_reason::text,
    (select count(*)::text from app_private.active_participations p where p.match_id=target),
    (select count(*)::text from app_private.match_settlements where match_id=target)];
end
$$;
select is(pg_temp.setup_boundary(command,offset_ms),
  case when offset_ms>=0 then array['expired','not_started','setup_timeout','0','0']
    when command='set_secret' then array['ok','playing',null,'2','0']
    else array['ok','not_started','setup_cancelled','0','0'] end,
  format('DB-23 DB-45 %s at %s ms from setup deadline',command,offset_ms))
from unnest(array['cancel_setup','set_secret']::app_private.match_command[]) command
cross join (values (-1),(0),(1)) boundary(offset_ms);

insert into games(label,id) values ('setup_cancel_race',pg_temp.fixture('room','2026-12-06 11:00+00'));
select is(pg_temp.command(id,1,'cancel_setup',base_time+interval '1 second')->>'reason',
  'ok','DB-23 first setup cancellation ends the match') from games where label='setup_cancel_race';
select is(pg_temp.command(id,2,'set_secret',base_time+interval '2 seconds','427')->>'reason',
  'stale_state','DB-23 second setup cannot reopen a cancelled match') from games where label='setup_cancel_race';

insert into games(label,id) values ('final_miss',pg_temp.fixture('room','2026-12-06 11:00+00'));
delete from app_private.api_probe_runs;
update app_private.match_clock set last_completed_at=null;
select pg_temp.setup(id,base_time) from games where label='final_miss';
select is(pg_temp.command(id,1,'submit_guess',base_time+interval '4 seconds','427',1,gen_random_uuid(),base_time+interval '5 seconds')->>'reason',
  'ok','DB-25 first correct guess enters final turn') from games where label='final_miss';
select ok(m.final_turn and m.deadline_at=base_time+interval '95 seconds'
  and (select count(*) from app_private.active_participations p where p.match_id=m.id)=2,
  'DB-17 DB-26 absence of connections keeps both slots and final clock')
from games join app_private.matches m using(id) where label='final_miss';
select is(pg_temp.command(id,2,'submit_guess',base_time+interval '6 seconds','123',2)->>'reason',
  'ok','DB-25 final incorrect guess is recorded') from games where label='final_miss';
select is((m.end_reason,m.winner_slot)::text,('solved',1)::text,'DB-25 unsuccessful final guess gives first player victory')
from games join app_private.matches m using(id) where label='final_miss';

-- The same target has no implicit authority for a spectator or unrelated account.
insert into games(label,id) select 'public_rpc',pg_temp.fixture('room',clock_timestamp());
create temp table public_calls(label text primary key,payload jsonb,response jsonb);
insert into public_calls(label,payload)
select 'setting',jsonb_build_object('bindingGeneration',1,'phase','setup','matchId',id,'operationId',gen_random_uuid(),'digits','012')
from games where label='public_rpc';
grant select,update on public_calls to authenticated;
select pg_temp.authenticate(id,1) from games where label='public_rpc';
set local role authenticated;
update public_calls set response=api.set_secret(payload) where label='setting';
reset role;
select is(response->>'reason','ok','DB-09 DB-20 authenticated owner uses public command and leading zero')
from public_calls where label='setting';
select ok(not (response ? 'digits'),'DB-09 setting receipt omits secret') from public_calls where label='setting';
create function pg_temp.check_invalid(payload jsonb) returns text[] language sql as $$
  select array[
    api.set_secret(payload||'{"digits":123}') ->> 'reason',
    api.set_secret(payload||'{"digits":"001"}') ->> 'reason',
    api.set_secret(payload||'{"digits":"０１２"}') ->> 'reason',
    api.set_secret(payload||'{"receivedAt":"2026-12-06T00:00:00Z"}') ->> 'reason',
    api.set_secret(payload||'{"phase":"finished"}') ->> 'reason',
    api.set_secret(payload||'{"matchId":"not-a-uuid"}') ->> 'reason',
    api.set_secret(payload||'{"bindingGeneration":2}') ->> 'reason',
    api.cancel_setup((payload-'digits')||'{"confirmed":"true"}') ->> 'reason',
    api.submit_guess(payload||'{"phase":"playing","turnNo":"1"}') ->> 'reason']
$$;
select is(pg_temp.check_invalid(payload),
  array['invalid_input','invalid_input','invalid_input','invalid_input','invalid_input','invalid_input','stale_binding','invalid_input','invalid_input'],
  'DB-09 DB-10 DB-20 valid binding, enum, UUID, JSON types, confirmation and authoritative clock only')
from public_calls where label='setting';
select is(array[
  api.set_secret(payload||jsonb_build_object('digits',digits))->>'reason',
  api.submit_guess(payload||jsonb_build_object('digits',digits,'phase','playing','turnNo',1))->>'reason'],
  array['invalid_input','invalid_input'],'DB-20 both number commands reject '||kind)
from public_calls cross join (values ('short','"01"'::jsonb),('long','"0123"'),('duplicate','"001"'),('empty','""'),
  ('null','null'),('full width','"０１２"'),('space','"012 "'),('numeric','123')) inputs(kind,digits);
select ok(not has_function_privilege('anon','api.set_secret(jsonb)','execute')
  and not has_function_privilege('service_role','api.submit_guess(jsonb)','execute')
  and not has_table_privilege('authenticated','app_private.match_secrets','select')
  and not has_table_privilege('authenticated','app_private.guesses','insert')
  and not has_function_privilege('authenticated','app_private.control_match(text,uuid,app_private.match_state,integer,timestamptz,uuid,timestamptz)','execute'),
  'DB-09 no direct secret, history or management entry access');

alter table games add column viewer uuid;
update games set viewer=pg_temp.new_account() where label in ('public_rpc','draw');
select pg_temp.as_actor(viewer) from games where label='public_rpc';
select is(api.set_secret(payload)->>'reason','forbidden','DB-09 unrelated authenticated user cannot set number')
from public_calls;
insert into app_private.active_participations(account_id,role,match_id,joined_at)
select viewer,'spectator',id,clock_timestamp() from games where label='public_rpc';
select is(api.set_secret(payload)->>'reason','forbidden','DB-09 spectator cannot set a number') from public_calls;

select ok(not (app_private.participation_view(g.viewer,clock_timestamp())->'participation' ? 'mySecret')
  and (app_private.participation_view(p.account_id,clock_timestamp())#>>'{participation,mySecret}')='012'
  and (app_private.participation_view(p.account_id,clock_timestamp())#>>'{participation,players,0,slot}') is not null,
  'DB-09 DB-22 spectator has no secret and participant sees only their own confirmed digits')
from games g join app_private.match_players p on p.match_id=g.id where label='public_rpc' and p.slot=1;

insert into games(label,id) values ('acl',pg_temp.fixture('random','2026-12-06 21:00+00'));
update games set viewer=pg_temp.new_account() where label='acl';
insert into app_private.active_participations(account_id,role,match_id,joined_at)
select viewer,'spectator',id,base_time from games where label='acl';
update games set base_time='2026-12-06 21:00+00' where label='acl';
select pg_temp.setup(id,base_time) from games where label='acl';
select is(pg_temp.command(id,1,'forfeit',base_time+interval '4 seconds')->>'reason','ok','DB-35 observed match ends')
from games where label='acl';
select ok(app_private.match_result_view(viewer,id,base_time+interval '5 seconds') ? 'history'
  and not (app_private.match_result_view(viewer,id,base_time+interval '5 seconds') ? 'settlement')
  and not exists(select from app_private.active_participations where account_id=viewer)
  and app_private.match_result_view(viewer,id,base_time+interval '720 hours 4 seconds') is null
  and app_private.match_result_view((select g.viewer from games g where g.label='draw'),id,base_time+interval '5 seconds') is null,
  'DB-35 result ACL and release are simultaneous, no spectator settlement or expired/third-party access')
from games where label='acl';

insert into games(label,id) values ('rate',pg_temp.fixture('room','2026-12-06 11:00+00'));
select is(pg_temp.command(id,1,'set_secret',base_time+interval '1 second','012',null,operation.op_id)->>'reason',
  'ok','DB-11 first match operation counts') from games,operation where label='rate';
create function pg_temp.rate_failures(target uuid,at_time timestamptz) returns text[] language plpgsql as $$
declare result text[] := array[]::text[];
begin
  for n in 1..20 loop
    result := result || (pg_temp.command(target,1,'set_secret',at_time,'987')->>'reason');
  end loop;
  return result;
end
$$;
select is(pg_temp.rate_failures(id,base_time+interval '2 seconds'),array_fill('stale_state'::text,array[19])||'rate_limited'::text,
  'DB-11 stale commands count toward twenty per ten seconds') from games where label='rate';
select is(pg_temp.command(id,1,'set_secret',base_time+interval '3 seconds','012',null,operation.op_id)->>'reason',
  'ok','DB-11 accepted replay bypasses limit') from games,operation where label='rate';
select is(pg_temp.command(id,1,'cancel_setup',base_time+interval '11 seconds')->>'reason',
  'ok','DB-11 command accepted at end of rate window') from games where label='rate';
select ok(not exists (select from pg_attribute where attrelid='app_private.command_receipts'::regclass
  and attnum>0 and not attisdropped and attname ~ '(digits|secret|digest|payload)'),
  'DB-29 receipts contain references instead of numbers and digests');

create function pg_temp.race(first_action text) returns text[]
language plpgsql as $$
declare
  base timestamptz := '2026-12-06 22:00+00';
  target uuid := pg_temp.fixture('room',base);
  result1 jsonb;
  result2 jsonb;
  game app_private.matches;
begin
  perform pg_temp.setup(target,base);
  perform pg_temp.command(target,1,'submit_guess',base+interval '4 seconds','890',1,
    gen_random_uuid(),base+interval '4 seconds');
  case first_action
    when 'guess' then
      result1 := pg_temp.command(target,2,'submit_guess',base+interval '5 seconds','012',2);
      result2 := pg_temp.command(target,2,'forfeit',base+interval '6 seconds');
    when 'forfeit' then
      result1 := pg_temp.command(target,2,'forfeit',base+interval '5 seconds');
      result2 := pg_temp.command(target,2,'submit_guess',base+interval '6 seconds','012',2);
    else
      result1 := pg_temp.command(target,2,'forfeit',base+interval '5 seconds');
      result2 := pg_temp.command(target,1,'forfeit',base+interval '6 seconds');
  end case;
  select * into game from app_private.matches where id=target;
  return array[result1->>'reason',result2->>'reason',game.end_reason::text,game.winner_slot::text,
    (game.ended_at=base+interval '5 seconds')::text,
    (select count(*)::text from app_private.guesses where match_id=target),
    (select count(*)::text from app_private.match_settlements where match_id=target)];
end
$$;
select is(pg_temp.race(action),expected,'DB-28 first terminal command wins: '||action)
from (values ('guess',array['ok','stale_state','solved','2','true','2','1']),
  ('forfeit',array['ok','stale_state','forfeit','1','true','1','1']),
  ('opposing forfeits',array['ok','stale_state','forfeit','1','true','1','1'])) scenarios(action,expected);

create function pg_temp.replay_guess() returns text[]
language plpgsql as $$
declare
  base timestamptz := '2026-12-06 22:10+00';
  target uuid := pg_temp.fixture('random',base);
  operation uuid := gen_random_uuid();
  results text[];
  game app_private.matches;
  evidence uuid;
begin
  perform pg_temp.setup(target,base);
  results := array[pg_temp.command(target,1,'submit_guess',base+interval '4 seconds','890',1,operation,
    base+interval '4 seconds')->>'reason'];
  results := results || (pg_temp.command(target,1,'submit_guess',base+interval '5 seconds','890',1,operation)->>'reason');
  results := results || (pg_temp.command(target,1,'submit_guess',base+interval '5 seconds','123',1,operation)->>'reason');
  results := results || (pg_temp.command(target,1,'submit_guess',base+interval '5 seconds','890',1)->>'reason');
  select * into game from app_private.matches where id=target;
  evidence := (app_private.manage_match('hold',target,game.state,game.turn_no,game.phase_started_at,null,null,
    base+interval '6 seconds')->>'incidentId')::uuid;
  perform app_private.manage_match('void',target,game.state,game.turn_no,game.phase_started_at,evidence,null,
    base+interval '7 seconds');
  results := results || (not (pg_temp.command(target,1,'submit_guess',base+interval '8 seconds','890',1,operation) ? 'guess'))::text;
  results := results || (pg_temp.command(target,1,'submit_guess',base+interval '720 hours 7 seconds','890',1,operation)->>'reason');
  results := results || (select count(*)::text from app_private.guesses where match_id=target);
  return results;
end
$$;
select is(pg_temp.replay_guess(),array['ok','ok','operation_conflict','stale_state','true','stale_state','1'],
  'DB-24 DB-29 active replay, changed digits, new ID on old turn, hidden void history and expired result ACL');

create function pg_temp.other_binding() returns text[]
language plpgsql as $$
declare
  base timestamptz := '2026-12-06 22:20+00';
  target uuid := pg_temp.fixture('room',base);
  alternate uuid := gen_random_uuid();
  first_actor uuid;
  result1 jsonb;
  result2 jsonb;
begin
  select account_id into first_actor from app_private.match_players where match_id=target and slot=1;
  insert into auth.users(id,is_anonymous) values(alternate,true);
  insert into app_private.auth_bindings(auth_user_id,account_id,generation) values(alternate,first_actor,2);
  result1 := pg_temp.command(target,1,'set_secret',base+interval '1 second','012');
  perform pg_temp.as_actor(alternate);
  result2 := app_private.play_match('set_secret',2,gen_random_uuid(),target,'987',null,base+interval '2 seconds');
  return array[result1->>'reason',result2->>'reason',
    (select (digits='012')::text from app_private.match_secrets where match_id=target)];
end
$$;
select is(pg_temp.other_binding(),array['ok','stale_state','true'],'DB-22 a second binding cannot change an existing secret');

select * from finish();
rollback;
