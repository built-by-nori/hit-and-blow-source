begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, pg_catalog;
select no_plan();
grant usage on schema extensions to authenticated;
do $$
declare routine regprocedure;
begin
  for routine in
    select d.objid::regprocedure from pg_depend d join pg_extension e on e.oid=d.refobjid
    where d.classid='pg_proc'::regclass and d.deptype='e' and e.extname='pgtap'
  loop
    execute format('grant execute on function %s to authenticated',routine);
  end loop;
end
$$;

select has_function('api','public_live_matches',array['jsonb'],'DB-30 public list');
select has_function('api','join_spectator',array['jsonb'],'DB-31 spectator admission');
select has_function('api','spectator_heartbeat',array['jsonb'],'DB-32 connection lease');
select has_function('api','get_match',array['jsonb'],'DB-33 authorized state');
select has_function('api','get_history',array['jsonb'],'DB-34 paged history');
select has_function('api','get_result',array['jsonb'],'DB-35 DB-36 result projection');
select has_function('api','set_rematch_intent',array['jsonb'],'DB-37 DB-38 rematch');
select has_function('app_private','can_subscribe',array['text'],'DB-39 topic authorization');

select app_private.lock_admission();
create temporary table actors(label text primary key,account_id uuid default gen_random_uuid(),auth_id uuid default gen_random_uuid());
insert into actors(label) select unnest(array['a','b','c','d','e','f','g','h','other','full','room_host','room_guest']);
insert into auth.users(id,is_anonymous) select auth_id,true from actors;
insert into app_private.accounts(id,public_user_id,registered_at)
select account_id,case when label not in ('c','d','e','f','g','h','other','full') then 'Player'||label end,
  case when label not in ('c','d','e','f','g','h','other','full') then clock_timestamp() end from actors;
insert into app_private.auth_bindings(auth_user_id,account_id) select auth_id,account_id from actors;
create temporary table scenarios(label text primary key,id uuid,base_time timestamptz,room_id uuid);
create temporary table connections(label text primary key,id uuid default gen_random_uuid(),scope_id uuid);
insert into connections(label) select unnest(array['c','c2','c3','d','e','f','g','h','other','full']);
grant select,update on actors,scenarios,connections to authenticated;

create function pg_temp.set_limit(new_limit integer) returns void language plpgsql as $$
begin
  set local role app_operator;
  perform app_private.set_admission_limit(new_limit);
  reset role;
end
$$;

create function pg_temp.be(actor text) returns void language sql as $$
  select set_config('request.jwt.claims',jsonb_build_object('sub',auth_id,'role','authenticated','is_anonymous',true)::text,true)
  from actors where label=actor
$$;
create function pg_temp.account(actor text) returns uuid language sql as $$
  select account_id from actors where label=actor
$$;
create function pg_temp.payload(target uuid) returns jsonb language sql as $$
  select jsonb_build_object('bindingGeneration',1,'matchId',target)
$$;
create function pg_temp.join_watch(actor text,target uuid,at_time timestamptz,code text default null) returns jsonb
language plpgsql as $$
declare response jsonb;
begin
  perform pg_temp.be(actor);
  response := app_private.spectator_command('join_spectator',1,
    (select participation_generation from app_private.accounts where id=pg_temp.account(actor)),
    gen_random_uuid(),target,code,(select id from connections where label=actor),false,at_time);
  update connections set scope_id=(response#>>'{participation,id}')::uuid where label=actor;
  return response;
end
$$;

grant execute on function pg_temp.payload(uuid) to authenticated;

insert into scenarios(label,id,base_time)
select 'random',app_private.start_setup('random',null,pg_temp.account('a'),pg_temp.account('b'),t,true),t
from (select clock_timestamp()-interval '1 second' t) base;
insert into app_private.active_participations (account_id,role,match_id,joined_at)
select actor,'player',id,base_time from scenarios
cross join lateral (values (pg_temp.account('a')),(pg_temp.account('b'))) p(actor);
select is(api.public_live_matches('{}')->'matches','[]'::jsonb,'DB-30 random setup excluded');
select is(pg_temp.join_watch('c',id,base_time)->>'reason','stale_state','DB-30 random setup cannot be joined') from scenarios;

update app_private.matches m set state='playing',turn_no=206,turn_slot=2,
  started_at=base_time,phase_started_at=base_time,deadline_at=base_time+interval '90 seconds',final_turn=true
from scenarios s where m.id=s.id;
insert into app_private.match_secrets
select id,slot,digits from scenarios cross join (values (1,'012'),(2,'345')) p(slot,digits);
insert into app_private.guesses(match_id,turn_no,player_slot,attempt_no,digits,hits,blows,accepted_at)
select id,n,case when n%2=1 then 1 else 2 end,(n+1)/2,'678',0,0,base_time
from scenarios cross join generate_series(1,205) n;

select is(jsonb_array_length(api.public_live_matches('{}')->'matches'),1,'DB-30 random final turn is listed');
select ok(not (api.public_live_matches('{}')#>'{matches,0,players,0}' ?| array['digits','accountId','deadlineAt']),
  'DB-30 public projection has summary fields only');
select is(pg_temp.join_watch(a.label,s.id,s.base_time)->>'reason','ok','DB-31 spectator admitted '||a.label)
from scenarios s cross join (values ('c'),('d'),('e'),('f'),('g')) a(label);
select is(pg_temp.join_watch('h',id,base_time)->>'reason','full','DB-31 sixth spectator rejected') from scenarios;
select is(jsonb_array_length(api.public_live_matches('{"vacanciesOnly":true}')->'matches'),0,'DB-30 hide full match');
select is(api.public_live_matches('{}')#>>'{matches,0,spectators}','5','DB-30 full match still listed');

select pg_temp.be('c');
do $$
begin
  perform set_config('realtime.topic','binding:'||topic_id::text,true)
  from app_private.auth_bindings where account_id=pg_temp.account('c');
end
$$;
select ok(app_private.can_subscribe(current_setting('realtime.topic')),'DB-39 current binding can subscribe');
set local role authenticated;
select is(api.get_match(pg_temp.payload(id))#>>'{participation,historyTail}','205','DB-34 observed history tail') from scenarios;
select ok(not (api.get_match(pg_temp.payload(id))->'participation' ? 'mySecret'),'DB-33 spectator cannot read either secret') from scenarios;
select ok(exists (select from realtime.messages where topic=current_setting('realtime.topic') and event='refresh'
    and payload='{}'::jsonb and private),
  'DB-39 authenticated receives only refresh signal on own topic');
select throws_ok($$insert into realtime.messages(topic,extension,event,payload)
  values (current_setting('realtime.topic'),'broadcast','refresh','{}')$$,'42501',null,
  'DB-39 client cannot send refresh');
select results_eq(
  $$select jsonb_array_length(api.get_history(pg_temp.payload(id)||jsonb_build_object('afterTurn',n,'throughTurn',205))->'rows')
    from scenarios cross join (values (0),(100),(200)) p(n) order by n$$,
  array[100,100,5],'DB-34 history pages 100 / 100 / 5');
select results_eq(
  $$select (entry->>'turnNo')::integer from scenarios cross join (values (0),(100),(200)) p(n)
    cross join lateral jsonb_array_elements(api.get_history(
      pg_temp.payload(id)||jsonb_build_object('afterTurn',n,'throughTurn',205))->'rows') entry order by 1$$,
  $$select generate_series(1,205)$$,'DB-34 no omitted or duplicated turns');
select is(api.get_history(pg_temp.payload(id)||'{"afterTurn":-1}')->>'reason','invalid_input','DB-10 invalid cursor rejected') from scenarios;
reset role;
select pg_temp.be('a');
set local role authenticated;
select is(api.get_match(pg_temp.payload(id))#>>'{participation,mySecret}','012','DB-33 first player sees own confirmed number') from scenarios;
select is((select count(*) from realtime.messages),0::bigint,'DB-39 another binding cannot receive') ;
reset role;
select pg_temp.be('b');
select is(api.get_match(pg_temp.payload(id))#>>'{participation,mySecret}','345','DB-33 second player sees own confirmed number') from scenarios;
select pg_temp.be('other');
select is(api.get_match(pg_temp.payload(id))->>'reason','forbidden','DB-33 outsider has no state access') from scenarios;

create function pg_temp.heartbeat(actor text,connection text,at_time timestamptz,disconnected boolean default false)
returns text language plpgsql as $$
begin
  perform pg_temp.be(actor);
  return (select app_private.spectator_command('spectator_heartbeat',1,null,null,
    (select scope_id from connections where label=actor),null,id,disconnected,at_time)->>'reason'
    from connections where label=connection);
end
$$;

do $$
declare second_auth uuid := gen_random_uuid();
begin
  insert into auth.users(id,is_anonymous) values(second_auth,true);
  insert into app_private.auth_bindings(auth_user_id,account_id) values(second_auth,pg_temp.account('c'));
  perform set_config('request.jwt.claims',jsonb_build_object('sub',second_auth,'role','authenticated','is_anonymous',true)::text,true);
end
$$;
select is(app_private.spectator_command('join_spectator',1,2,gen_random_uuid(),s.id,null,c2.id,false,s.base_time+interval '5 seconds')->>'reason',
  'ok','DB-17 DB-32 second connection reuses same account slot')
from scenarios s,connections c2 where c2.label='c2';
select is(pg_temp.heartbeat('c','c',base_time+interval '6 seconds',true),'ok','DB-32 one connection closes explicitly') from scenarios;
select is(app_private.spectator_until(c.scope_id,null),s.base_time+interval '45 seconds',
  'DB-32 last surviving connection expires ten seconds after acceptance, followed by 30-second grace')
from scenarios s,connections c where c.label='c';
select is(app_private.spectator_command('join_spectator',1,2,gen_random_uuid(),s.id,null,c3.id,false,s.base_time+interval '44.999 seconds')->>'reason',
  'ok','DB-32 reconnect at L+29.999 seconds keeps the same slot')
from scenarios s,connections c3 where c3.label='c3';
select pg_temp.be('c');
select is(app_private.spectator_command('join_spectator',1,r.admission_generation,r.operation_id,s.id,null,
  r.connection_id,false,s.base_time+interval '45 seconds')#>>'{participation,id}',r.result_id::text,
  'DB-29 accepted reconnect replays against the original participation')
from scenarios s join app_private.command_receipts r on r.match_id=s.id
join connections c on c.id=r.connection_id where c.label='c3';
select is((select last_seen_at from app_private.spectator_connections c
  join connections f on f.id=c.connection_id where f.label='c3'),
  base_time+interval '44.999 seconds','DB-29 accepted reconnect replay does not extend the lease') from scenarios;
select is(pg_temp.heartbeat('c','c',base_time+interval '45 seconds',true),'ok','DB-32 late disconnect is idempotent') from scenarios;
select is(pg_temp.heartbeat('c','c3',base_time+interval '45 seconds'),'ok','DB-32 old disconnect leaves new connection active') from scenarios;
select is(pg_temp.heartbeat('g','g',base_time+interval '40 seconds'),'stale_state','DB-32 heartbeat at L+30 does not restore') from scenarios;
select is(pg_temp.heartbeat('f','f',base_time+interval '40.001 seconds'),'stale_state','DB-32 heartbeat after deadline does not restore') from scenarios;
select is((select count(*) from app_private.command_receipts where operation_kind='spectator_heartbeat'),0::bigint,'DB-32 no heartbeat receipts');
select is(pg_temp.join_watch('h',id,base_time+interval '45 seconds')->>'reason','ok','DB-31 expiry permits next watcher') from scenarios;

select pg_temp.be('h');
select is(app_private.spectator_command('leave_spectator',1,2,gen_random_uuid(),scope_id,null,null,false,
  base_time+interval '46 seconds')->>'reason','ok','DB-31 explicit leave releases slot immediately')
from scenarios,connections where connections.label='h';

select ok(app_private.finish_match(id,'forfeit',2::smallint,base_time+interval '46 seconds',base_time+interval '46 seconds'),
  'DB-35 valid termination') from scenarios;
select ok(app_private.match_result_view(pg_temp.account('c'),id,base_time+interval '47 seconds',false) ? 'players'
  and not (app_private.match_result_view(pg_temp.account('c'),id,base_time+interval '47 seconds',false) ? 'settlement')
  and app_private.match_result_view(pg_temp.account('h'),id,base_time+interval '47 seconds',false) is null
  and app_private.match_result_view(pg_temp.account('g'),id,base_time+interval '47 seconds',false) is null,
  'DB-35 live watcher can read results, explicit exit and expired lease cannot') from scenarios;
select pg_temp.be('c');
select is(app_private.spectator_command('join_spectator',1,r.admission_generation,r.operation_id,s.id,null,
  r.connection_id,false,s.base_time+interval '47 seconds')->>'resultId',s.id::text,
  'DB-29 terminal replay returns only authorized result reference')
from scenarios s join app_private.command_receipts r on r.match_id=s.id
where r.account_id=pg_temp.account('c') and r.operation_kind='join_spectator'
  and r.connection_id=(select id from connections where label='c');
select pg_temp.be('g');
select is(app_private.spectator_command('join_spectator',1,r.admission_generation,r.operation_id,s.id,null,
  r.connection_id,false,s.base_time+interval '47 seconds')->>'reason','stale_state',
  'DB-29 accepted join replay cannot restore expired result ACL')
from scenarios s join app_private.command_receipts r on r.match_id=s.id
where r.account_id=pg_temp.account('g') and r.operation_kind='join_spectator';
select is((select count(*) from app_private.active_participations),0::bigint,'DB-35 termination releases players and spectators');


create function pg_temp.room_game(label text,host text,guest text,at_time timestamptz) returns uuid language plpgsql as $$
declare room app_private.rooms;
declare target uuid;
begin
  room := app_private.create_wait_room(pg_temp.account(host),at_time);
  perform app_private.acquire_participation(pg_temp.account(host),'player',room.id,null,null,at_time);
  perform app_private.acquire_participation(pg_temp.account(guest),'player',room.id,null,null,at_time);
  target := app_private.start_setup('room',room.id,pg_temp.account(host),pg_temp.account(guest),at_time,true);
  insert into scenarios values(label,target,at_time,room.id);
  return target;
end
$$;
create function pg_temp.offer(actor text,kind text,target uuid,wants boolean,at_time timestamptz,conn uuid default null)
returns jsonb language plpgsql as $$
begin
  perform pg_temp.be(actor);
  return app_private.rematch_command(kind,1,gen_random_uuid(),target,wants,conn,at_time);
end
$$;
select pg_temp.room_game('room','room_host','room_guest',clock_timestamp()-interval '7 seconds');
select is(pg_temp.join_watch('d',null,s.base_time,r.code)->>'reason','ok','DB-30 room spectator uses code during setup')
from scenarios s join app_private.rooms r on r.id=s.room_id where s.label='room';
select is(pg_temp.join_watch('e',null,s.base_time+interval '1 millisecond',r.code)->>'reason','ok','DB-38 second ordered watcher admitted')
from scenarios s join app_private.rooms r on r.id=s.room_id where s.label='room';

select ok(app_private.finish_match(id,'setup_cancelled',null,base_time+interval '10 milliseconds',base_time+interval '10 milliseconds'),
  'DB-36 DB-37 room game stopped during setup') from scenarios where label='room';
select pg_temp.be('d');
select ok(not (api.get_result(pg_temp.payload(id)) ?| array['players','history','settlement','historyTail'])
  and api.get_result(pg_temp.payload(id))->>'state'='not_started',
  'DB-36 non-started spectator result hides game details') from scenarios where label='room';
select is(api.get_history(pg_temp.payload(id))->>'reason','forbidden','DB-36 old history cursor cannot reveal non-started result')
from scenarios where label='room';
select is(api.get_match(pg_temp.payload(id))->>'resultId',id::text,'DB-36 old state only redirects to allowed result')
from scenarios where label='room';
select is(pg_temp.offer('room_host','set_rematch_intent',id,true,base_time+interval '1 second')#>>'{rematch,status}','open',
  'DB-37 one intent does not create a match') from scenarios where label='room';
select is(pg_temp.offer('room_host','set_rematch_intent',id,false,base_time+interval '2 seconds')#>>'{rematch,firstWants}','false',
  'DB-37 first player can cancel intent') from scenarios where label='room';
select is(pg_temp.offer('d','set_watch_continuation',s.id,true,s.base_time+interval '2 seconds',c.id)#>>'{rematch,watchWants}','true',
  'DB-38 first watcher opts in') from scenarios s,connections c where s.label='room' and c.label='d';
select is(pg_temp.offer('e','set_watch_continuation',s.id,true,s.base_time+interval '2 seconds',c.id)#>>'{rematch,watchWants}','true',
  'DB-38 second watcher opts in') from scenarios s,connections c where s.label='room' and c.label='e';
select pg_temp.set_limit(3);
select is(pg_temp.offer('room_host','set_rematch_intent',id,true,base_time+interval '3 seconds')#>>'{rematch,status}','open',
  'DB-37 renewed first intent waits') from scenarios where label='room';
select is(pg_temp.offer('room_guest','set_rematch_intent',id,true,base_time+interval '4 seconds')#>>'{rematch,status}','started',
  'DB-38 both intents reserve two player slots and the sole remaining spectator slot') from scenarios where label='room';
select results_eq($$select label from actors join app_private.active_participations using(account_id) order by label$$,
  array['d','room_guest','room_host'],'DB-38 oldest eligible watcher wins remaining slot');
select ok(o.next_match_id<>s.id and r.current_match_id=o.next_match_id and m.state='setup'
  and not exists (select from app_private.guesses g where g.match_id=m.id),
  'DB-38 rematch has new ID and empty history with same room')
from scenarios s join app_private.rematch_offers o on o.match_id=s.id
join app_private.rooms r on r.id=s.room_id join app_private.matches m on m.id=o.next_match_id where s.label='room';
select ok(exists (select from app_private.spectator_connections c
  join app_private.active_participations p on p.id=c.participation_id
  where p.account_id=pg_temp.account('d') and c.continuation_id is null),
  'DB-38 continuing watcher keeps live connections with new scope');
select is(app_private.rematch_view(pg_temp.account('e'),id,base_time+interval '5 seconds')#>>'{rematch,watchStatus}','full',
  'DB-38 eligible overflow watcher receives a capacity outcome') from scenarios where label='room';
select pg_temp.be('e');
select is(api.get_result(pg_temp.payload(s.id))#>>'{rematch,watchRetryCode}',
  r.code,'DB-38 overflow watcher can retry using the same room code')
from scenarios s join app_private.rooms r on r.id=s.room_id where label='room';
select ok(not (app_private.rematch_view(pg_temp.account('d'),id,base_time+interval '5 seconds')->'rematch' ? 'watchRetryCode')
  and not (app_private.rematch_view(pg_temp.account('room_host'),id,base_time+interval '5 seconds')->'rematch' ? 'watchRetryCode'),
  'DB-38 retry code is projected only for an authorized overflow watcher')
from scenarios where label='room';
select pg_temp.set_limit(50);
select is(pg_temp.join_watch('e',null,s.base_time+interval '6 seconds',r.code)#>>'{participation,matchId}',
  o.next_match_id::text,'DB-38 overflow watcher can manually join the new match when capacity is available')
from scenarios s join app_private.rooms r on r.id=s.room_id join app_private.rematch_offers o on o.match_id=s.id
where s.label='room';
select app_private.finish_match(next_match_id,'system_failure',null,clock_timestamp(),clock_timestamp())
from app_private.rematch_offers where status='started';
select pg_temp.be('d');
select is((select api.get_result(pg_temp.payload(next_match_id))->>'state' from app_private.rematch_offers where status='started'),
  'void','DB-36 authorized spectator can still read void reason');
select is((select api.get_history(pg_temp.payload(next_match_id))->>'reason' from app_private.rematch_offers where status='started'),
  'forbidden','DB-36 void history denied even to terminal audience');
select ok(not exists (select from app_private.rematch_offers o where o.match_id in (
  select id from app_private.matches where state='void')),'DB-37 void result has no offer');

select pg_temp.room_game('full','room_host','room_guest',clock_timestamp()-interval '2 seconds');
select app_private.finish_match(id,'setup_timeout',null,base_time+interval '1 second',base_time+interval '1 second')
from scenarios where label='full';
select pg_temp.set_limit(1);
select is(pg_temp.offer('room_host','set_rematch_intent',id,true,base_time+interval '2 seconds')#>>'{rematch,status}','open',
  'DB-16 DB-38 first intent uses no slot despite low global limit') from scenarios where label='full';
select is(pg_temp.offer('room_guest','set_rematch_intent',id,true,base_time+interval '3 seconds')#>>'{rematch,status}','full',
  'DB-38 one slot cannot partially admit two players') from scenarios where label='full';
select is((select count(*) from app_private.active_participations),0::bigint,'DB-38 failed rematch admits nobody');
select pg_temp.set_limit(50);

select pg_temp.room_game('expiry','room_host','room_guest',clock_timestamp()-interval '2 seconds');
select app_private.finish_match(id,'setup_timeout',null,base_time+interval '1 second',base_time+interval '1 second')
from scenarios where label='expiry';
select is(pg_temp.offer('room_host','set_rematch_intent',id,true,base_time+interval '300.999 seconds')#>>'{rematch,status}','open',
  'DB-37 rematch accepts intent immediately before deadline') from scenarios where label='expiry';
select is(pg_temp.offer('room_guest','set_rematch_intent',id,true,base_time+interval '301 seconds')->>'reason','expired',
  'DB-37 rematch expires at exactly five minutes') from scenarios where label='expiry';
select is(pg_temp.offer('room_guest','set_rematch_intent',id,true,base_time+interval '301.001 seconds')->>'reason','expired',
  'DB-37 delayed intent leaves expired offer closed') from scenarios where label='expiry';
select ok(app_private.match_result_view(pg_temp.account('room_guest'),id,base_time+interval '302 seconds',false) is not null,
  'DB-37 expired offer does not remove result access') from scenarios where label='expiry';


select pg_temp.be('a');
select ok(not exists(select from app_private.active_participations where account_id=pg_temp.account('a')),
  'DB-19 result viewing reserves no random wait');
update app_private.matches set ended_at=clock_timestamp()-interval '1 second',
  expires_at=clock_timestamp()-interval '1 second'+interval '720 hours'
where id=(select id from scenarios where label='random');
select is(api.get_result(pg_temp.payload(id))->>'reason','ok','DB-19 valid random result accessible') from scenarios where label='random';
select is(api.join_random(jsonb_build_object('bindingGeneration',1,'participationGeneration',
  (select participation_generation from app_private.accounts where id=pg_temp.account('a')),
  'operationId',gen_random_uuid(),'resultId',id))#>>'{participation,state}','waiting_random',
  'DB-19 explicit next opponent uses the normal random wait') from scenarios where label='random';
select ok(q.expires_at between statement_timestamp()+interval '4 minutes 59 seconds' and statement_timestamp()+interval '5 minutes 1 second',
  'DB-19 explicit next opponent uses a five-minute wait')
from app_private.random_waits q where q.account_id=pg_temp.account('a');
select app_private.end_wait(id,'random','cancelled',clock_timestamp()) from app_private.random_waits;

select pg_temp.room_game('held','room_host','room_guest',clock_timestamp()-interval '3 minutes');
select app_private.record_match_incident(m,'management',m.phase_started_at,m.phase_started_at)
from app_private.matches m join scenarios s on s.id=m.id where s.label='held';
-- Inject a previously admitted watcher whose sudden-disconnect grace elapsed.
insert into app_private.active_participations(account_id,role,match_id,joined_at,absent_since)
select pg_temp.account('h'),'spectator',id,base_time,base_time+interval '10 seconds' from scenarios where label='held';
select pg_temp.room_game('held_rematch_expiry','a','b',base_time-interval '2 minutes 1 second')
from scenarios where label='held';
select app_private.finish_match(id,'setup_timeout',null,base_time+interval '1 second',base_time+interval '1 second')
from scenarios where label='held_rematch_expiry';
select is(o.status,'open','DB-42 other room starts with an open rematch')
from scenarios s join app_private.rematch_offers o on o.match_id=s.id where s.label='held_rematch_expiry';
select app_private.maintain_match_clock(o.deadline_at)
from scenarios s join app_private.rematch_offers o on o.match_id=s.id where s.label='held_rematch_expiry';
select is(o.status,'expired','DB-42 maintenance closes the other room rematch at its deadline during hold')
from scenarios s join app_private.rematch_offers o on o.match_id=s.id where s.label='held_rematch_expiry';
select ok(not exists(select from app_private.active_participations where account_id=pg_temp.account('h'))
  and exists (select from app_private.matches m join scenarios s on s.id=m.id
    join app_private.match_incidents i on i.match_id=m.id
    where s.label='held' and m.state='setup' and m.deadline_at=s.base_time+interval '60 seconds'
      and i.kind='management' and i.confirmed_through is null),
  'DB-42 watcher expires while the other match stays held at its original deadline');

-- Account-wide capacity includes different participant roles.
insert into app_private.accounts(public_user_id,registered_at)
select 'Capacity'||n,clock_timestamp() from generate_series(1,47) n;
insert into app_private.active_participations(account_id,role,match_id,joined_at)
select a.id,'player',s.id,clock_timestamp() from app_private.accounts a cross join scenarios s
where a.public_user_id like 'Capacity%' and s.label='held';
delete from app_private.active_participations
where account_id=(select id from app_private.accounts where public_user_id='Capacity47');
select is((select count(*) from app_private.active_participations),48::bigint,
  'DB-16 capacity fixture starts with 48 occupied slots');
select is(pg_temp.join_watch('f',null,clock_timestamp(),r.code)->>'reason','stale_state',
  'DB-30 held or expired room match cannot accept new watcher')
from scenarios s join app_private.rooms r on r.id=s.room_id where s.label='held';

insert into scenarios(label,id,base_time,room_id)
select 'waiting',null,clock_timestamp(),(app_private.create_wait_room(pg_temp.account('a'),clock_timestamp())).id;
select app_private.acquire_participation(pg_temp.account('a'),'player',room_id,null,null,clock_timestamp())
from scenarios where label='waiting';
select is((select count(*) from app_private.active_participations),49::bigint,'DB-16 mixed roles occupy 49 slots');
select is(pg_temp.join_watch('f',null,clock_timestamp(),r.code)->>'reason','ok','DB-16 DB-30 50th participant observes waiting room')
from scenarios s join app_private.rooms r on r.id=s.room_id where s.label='waiting';
select is(pg_temp.join_watch('g',null,clock_timestamp(),r.code)->>'reason','full','DB-16 DB-31 51st participant is rejected')
from scenarios s join app_private.rooms r on r.id=s.room_id where s.label='waiting';

delete from app_private.active_participations p using app_private.accounts a
where p.account_id=a.id and a.public_user_id like 'Capacity%';
select app_private.finish_match(id,'system_failure',null,clock_timestamp(),clock_timestamp())
from scenarios where label='held';
select app_private.end_wait(room_id,'room','cancelled',clock_timestamp()) from scenarios where label='waiting';

select pg_temp.room_game('setting','room_host','room_guest',clock_timestamp()-interval '3 seconds');
select pg_temp.be('room_host');
select is(app_private.play_match('set_secret',1,gen_random_uuid(),id,'012',null,
  base_time+interval '1 second',base_time+interval '1 second')->>'reason','ok',
  'DB-22 first player confirms during setup') from scenarios where label='setting';
select is(pg_temp.join_watch('d',null,s.base_time+interval '1 second',r.code)->>'reason','ok',
  'DB-22 spectator count changes after first confirmation')
from scenarios s join app_private.rooms r on r.id=s.room_id where s.label='setting';
select pg_temp.be('room_guest');
select is(app_private.play_match('set_secret',1,gen_random_uuid(),id,'345',null,
  base_time+interval '2 seconds',base_time+interval '2 seconds')->>'state','playing',
  'DB-22 second confirmation is valid despite spectator version change') from scenarios where label='setting';
select is((select count(*) from app_private.active_participations p join scenarios s on p.match_id=s.id
  where s.label='setting' and p.role='spectator'),1::bigint,'DB-22 spectator stays in the match after setup');

select pg_temp.be('f');
select is(api.join_spectator(jsonb_build_object('bindingGeneration',1,'participationGeneration',1,
  'operationId',gen_random_uuid(),'connectionId',gen_random_uuid(),'code',234567))->>'reason','invalid_input',
  'DB-10 room invitation codes must be JSON strings');

-- Only the terminal random kinds that offer a next opponent accept resultId.
select app_private.finish_match(id,'system_failure',null,clock_timestamp(),clock_timestamp())
from scenarios where label='setting';
insert into scenarios(label,id,base_time)
select label,app_private.start_setup('random',null,pg_temp.account('a'),pg_temp.account('b'),t,true),t
from (select clock_timestamp()-interval '1 second' t) clock
cross join (values ('random_cancelled'),('random_void')) outcomes(label);
select app_private.finish_match(id,case label when 'random_cancelled' then 'setup_cancelled'::app_private.match_end_reason
  else 'system_failure' end,null,base_time,base_time)
from scenarios where label in ('random_cancelled','random_void');
select pg_temp.be('a');
select is(api.join_random(jsonb_build_object('bindingGeneration',1,'participationGeneration',
  (select participation_generation from app_private.accounts where id=pg_temp.account('a')),
  'operationId',gen_random_uuid(),'resultId',id))->>'reason','forbidden','DB-19 void result has no next opponent operation')
from scenarios where label='random_void';
select is(api.join_random(jsonb_build_object('bindingGeneration',1,'participationGeneration',
  (select participation_generation from app_private.accounts where id=pg_temp.account('a')),
  'operationId',gen_random_uuid(),'resultId',id))#>>'{participation,state}','waiting_random',
  'DB-19 cancelled random setup can explicitly start a new ordinary wait')
from scenarios where label='random_cancelled';
select app_private.end_wait(id,'random','cancelled',clock_timestamp()) from app_private.random_waits;

select pg_temp.room_game('two_slots','room_host','room_guest',clock_timestamp()-interval '7 seconds');
select is(pg_temp.join_watch('d',null,s.base_time,r.code)->>'reason','ok','DB-38 watcher joins two-slot scenario')
from scenarios s join app_private.rooms r on r.id=s.room_id where s.label='two_slots';
select app_private.finish_match(id,'setup_timeout',null,base_time+interval '1 second',base_time+interval '1 second')
from scenarios where label='two_slots';
select pg_temp.offer('d','set_watch_continuation',s.id,true,s.base_time+interval '2 seconds',c.id)
from scenarios s,connections c where s.label='two_slots' and c.label='d';
select pg_temp.set_limit(2);
select pg_temp.offer('room_host','set_rematch_intent',id,true,base_time+interval '3 seconds')#>>'{rematch,status}'
from scenarios where label='two_slots';
select is(pg_temp.offer('room_guest','set_rematch_intent',id,true,base_time+interval '4 seconds')#>>'{rematch,status}',
  'started','DB-38 exactly two slots start rematch without spectator') from scenarios where label='two_slots';
select is((select count(*) from app_private.active_participations),2::bigint,'DB-38 two slots are reserved exclusively for players');
select pg_temp.set_limit(50);
select app_private.finish_match(o.next_match_id,'setup_cancelled',null,clock_timestamp(),clock_timestamp())
from app_private.rematch_offers o join scenarios s on s.id=o.match_id where s.label='two_slots';
select pg_temp.be('room_host');
select is(api.close_rematch(pg_temp.payload(o.next_match_id)||jsonb_build_object('operationId',gen_random_uuid()))#>>'{rematch,status}',
  'closed','DB-37 explicit return closes room rematch') from app_private.rematch_offers o
join scenarios s on s.id=o.match_id where s.label='two_slots';

select pg_temp.room_game('mixed_watch','room_host','room_guest',clock_timestamp()+interval '2 minutes');
select is(pg_temp.join_watch(f.label,null,s.base_time+f.offset_time*interval '1 millisecond',r.code)->>'reason','ok',
  'DB-38 mixed continuation fixture joins: '||f.label)
from scenarios s join app_private.rooms r on r.id=s.room_id
cross join (values ('c',1),('d',2),('e',3),('f',4)) f(label,offset_time)
where s.label='mixed_watch';
select app_private.finish_match(id,'setup_cancelled',null,base_time+interval '1 second',base_time+interval '1 second')
from scenarios where label='mixed_watch';
select is(pg_temp.offer(c.label,'set_watch_continuation',s.id,true,s.base_time+interval '2 seconds',c.id)
    #>>'{rematch,watchWants}','true','DB-38 mixed continuation fixture opts in: '||c.label)
from scenarios s cross join connections c where s.label='mixed_watch' and c.label in ('c','d','e','f');
select pg_temp.offer('d','set_watch_continuation',s.id,false,s.base_time+interval '3 seconds')
from scenarios s where s.label='mixed_watch';
insert into scenarios(label,id,base_time,room_id)
select 'other_watch',null,s.base_time,r.id
from scenarios s cross join lateral app_private.create_wait_room(pg_temp.account('a'),s.base_time) r
where s.label='mixed_watch';
select app_private.acquire_participation(pg_temp.account('a'),'player',room_id,null,null,base_time)
from scenarios where label='other_watch';
select is(pg_temp.join_watch('e',null,s.base_time+interval '10 seconds',r.code)->>'reason','ok',
  'DB-38 previous continuing watcher enters a separate room')
from scenarios s join app_private.rooms r on r.id=s.room_id where s.label='other_watch';
select is(pg_temp.offer('f','set_watch_continuation',s.id,true,s.base_time+interval '35 seconds',gen_random_uuid())
    #>>'{rematch,watchWants}','true','DB-38 later watcher reconnects during lease grace')
from scenarios s where s.label='mixed_watch';
select ok(
  exists (select from app_private.rematch_watch w where w.match_id=s.id and w.account_id=pg_temp.account('c')
    and app_private.spectator_until(w.id,w.joined_at)<=s.base_time+interval '43 seconds')
  and not exists (select from app_private.rematch_watch w where w.match_id=s.id
    and w.account_id in (pg_temp.account('d'),pg_temp.account('e'))),
  'DB-38 first watcher has expired, explicit exit and different participation removed the other intents')
from scenarios s where s.label='mixed_watch';
select pg_temp.set_limit(5);
select pg_temp.offer('room_host','set_rematch_intent',id,true,base_time+interval '43 seconds')
from scenarios where label='mixed_watch';
select is(pg_temp.offer('room_guest','set_rematch_intent',id,true,base_time+interval '44 seconds')#>>'{rematch,status}',
  'started','DB-38 mixed eligibility does not prevent the rematch') from scenarios where label='mixed_watch';
select results_eq($$
  select a.label from scenarios s join app_private.rematch_offers o on o.match_id=s.id
  join app_private.active_participations p on p.match_id=o.next_match_id join actors a using(account_id)
  where s.label='mixed_watch' order by a.label
$$,array['f','room_guest','room_host'],'DB-38 only the eligible live watcher gets the remaining slot');
select ok(exists (select from scenarios s join app_private.active_participations p on p.room_id=s.room_id
  where s.label='other_watch' and p.role='spectator' and p.account_id=pg_temp.account('e')),
  'DB-38 earlier spectator keeps the separate participation');
select app_private.finish_match(o.next_match_id,'system_failure',null,s.base_time+interval '45 seconds',
  s.base_time+interval '45 seconds')
from app_private.rematch_offers o join scenarios s on s.id=o.match_id where s.label='mixed_watch';
select app_private.end_wait(room_id,'room','cancelled',base_time+interval '45 seconds')
from scenarios where label='other_watch';
select pg_temp.set_limit(50);

create temporary table room_replays(
  cause app_private.match_end_reason primary key, match_id uuid, room_id uuid,
  accepted_at timestamptz, payload jsonb, denied_payload jsonb
);
create function pg_temp.prepare_room_replay(cause app_private.match_end_reason) returns void
language plpgsql as $$
declare
  started_at timestamptz := clock_timestamp()-interval '10 seconds';
  original_room app_private.rooms := app_private.create_wait_room(pg_temp.account('room_host'),started_at);
  game uuid;
  original_scope uuid;
  request jsonb;
  denied_request jsonb;
begin
  perform app_private.acquire_participation(pg_temp.account('room_host'),'player',original_room.id,null,null,started_at);
  perform pg_temp.be('h');
  request := jsonb_build_object('bindingGeneration',1,'operationId',gen_random_uuid(),
    'participationGeneration',(select participation_generation from app_private.accounts where id=pg_temp.account('h')),
    'code',original_room.code,'connectionId',gen_random_uuid());
  original_scope := (app_private.spectator_command('join_spectator',1,(request->>'participationGeneration')::integer,
    (request->>'operationId')::uuid,null,original_room.code,(request->>'connectionId')::uuid,false,started_at)
    #>>'{participation,id}')::uuid;
  if original_scope is null then raise exception 'room spectator fixture rejected'; end if;

  perform pg_temp.be('other');
  denied_request := request || jsonb_build_object('operationId',gen_random_uuid(),'connectionId',gen_random_uuid(),
    'participationGeneration',(select participation_generation from app_private.accounts where id=pg_temp.account('other')));
  original_scope := (app_private.spectator_command('join_spectator',1,(denied_request->>'participationGeneration')::integer,
    (denied_request->>'operationId')::uuid,null,original_room.code,(denied_request->>'connectionId')::uuid,false,started_at)
    #>>'{participation,id}')::uuid;
  if original_scope is null then raise exception 'departing spectator fixture rejected'; end if;

  perform app_private.acquire_participation(pg_temp.account('room_guest'),'player',original_room.id,null,null,started_at);
  game := app_private.start_setup('room',original_room.id,pg_temp.account('room_host'),pg_temp.account('room_guest'),started_at,true);
  perform app_private.spectator_command('leave_spectator',1,(denied_request->>'participationGeneration')::integer+1,
    gen_random_uuid(),original_scope,null,null,false,started_at+interval '1 second');
  if cause='forfeit' then
    insert into app_private.match_secrets values (game,1,'012'),(game,2,'345');
    insert into app_private.guesses values (game,1,1,1,'678',0,0,started_at+interval '1 second');
  end if;
  perform app_private.finish_match(game,cause,case when cause='forfeit' then 2::smallint end,
    started_at+interval '2 seconds',started_at+interval '2 seconds');
  update app_private.rematch_offers set status='closed' where match_id=game;
  insert into room_replays values(cause,game,original_room.id,started_at,request,denied_request);
end
$$;

select pg_temp.prepare_room_replay('forfeit');
select pg_temp.prepare_room_replay('setup_cancelled');
select pg_temp.prepare_room_replay('system_failure');

select pg_temp.be('h');
select is(api.join_spectator(payload),jsonb_build_object('reason','ok','resultId',match_id),
  'DB-29 closed room replay returns original result reference: '||cause)
from room_replays order by cause;
select results_eq($$
  select api.get_result(pg_temp.payload(match_id))->>'state' from room_replays order by cause::text
$$,array['finished','not_started','void'],'DB-29 original reference resolves to the correct terminal kind');
select ok(api.get_result(pg_temp.payload(match_id)) ? 'players'
    and api.get_history(pg_temp.payload(match_id))->>'reason'='ok',
  'DB-29 valid terminal reference permits authorized result and history') from room_replays where cause='forfeit';
select ok(not (api.get_result(pg_temp.payload(match_id)) ?| array['players','history','historyTail','settlement'])
    and api.get_history(pg_temp.payload(match_id))->>'reason'='forbidden',
  'DB-29 nonvalid terminal replay grants no detailed projection: '||cause)
from room_replays where cause<>'forfeit' order by cause;
select pg_temp.be('other');
select is(api.join_spectator(denied_payload),'{"reason":"stale_state"}'::jsonb,
  'DB-29 spectator who left cannot replay their way into result ACL') from room_replays where cause='forfeit';

select pg_temp.be('h');
create temporary table reused_room as
select r.* from room_replays s
cross join lateral app_private.create_wait_room(pg_temp.account('a'),clock_timestamp(),s.payload->>'code') r
where s.cause='forfeit';
select ok(r.id<>s.room_id and r.code=s.payload->>'code',
  'DB-29 the live room actually reuses the original code')
from reused_room r,room_replays s where s.cause='forfeit';
select app_private.acquire_participation(pg_temp.account('a'),'player',id,null,null,clock_timestamp())
from reused_room;
select is(api.join_spectator(payload || jsonb_build_object('code',' '||lower(payload->>'code')||' ')),
  jsonb_build_object('reason','ok','resultId',match_id),
  'DB-29 normalized replay with reused code returns the old match') from room_replays where cause='forfeit';
select is(api.join_spectator(payload || jsonb_build_object('code',case when payload->>'code'='ZZZZZZ'
  then 'YYYYYY' else 'ZZZZZZ' end))->>'reason','operation_conflict','DB-29 changed room code is rejected')
from room_replays where cause='forfeit';
select is(api.join_spectator(payload || jsonb_build_object('connectionId',gen_random_uuid()))->>'reason',
  'operation_conflict','DB-29 changed connection is rejected') from room_replays where cause='forfeit';
select is(api.join_spectator((payload-'code')||jsonb_build_object('matchId',room_id))->>'reason',
  'operation_conflict','DB-29 switching room code input to a UUID is rejected') from room_replays where cause='forfeit';
select is(api.leave_spectator(payload-'code'-'connectionId'||jsonb_build_object('participationId',gen_random_uuid()))->>'reason',
  'operation_conflict','DB-29 spectator receipt cannot be reused by another command') from room_replays where cause='forfeit';

create temporary table replay_snapshot as
select (select participation_generation from app_private.accounts where id=pg_temp.account('h')) generation,
  (select count(*) from app_private.command_receipts where account_id=pg_temp.account('h')) receipts,
  (select attempts from app_private.rate_limits where subject_id=pg_temp.account('h') and rate_group='admission') attempts,
  (select state_version from app_private.rooms where id=(select id from reused_room)) version;

create function pg_temp.replay_at(request jsonb,at_time timestamptz) returns jsonb language sql as $$
  select app_private.spectator_command('join_spectator',1,(request->>'participationGeneration')::integer,
    (request->>'operationId')::uuid,null,request->>'code',(request->>'connectionId')::uuid,false,at_time)
$$;
select is(pg_temp.replay_at(payload,accepted_at+interval '24 hours'-interval '1 millisecond'),
  jsonb_build_object('reason','ok','resultId',match_id),'DB-29 replay succeeds just before receipt retention ends')
from room_replays where cause='forfeit';
select ok(not exists(select from app_private.active_participations where account_id=pg_temp.account('h'))
  and generation=(select participation_generation from app_private.accounts where id=pg_temp.account('h'))
  and receipts=(select count(*) from app_private.command_receipts where account_id=pg_temp.account('h'))
  and attempts=(select attempts from app_private.rate_limits where subject_id=pg_temp.account('h') and rate_group='admission')
  and version=(select state_version from app_private.rooms where id=(select id from reused_room))
  and exists (select from app_private.active_participations where room_id=(select id from reused_room)),
  'DB-29 replay does not renew, admit, expire the reused room, consume quota or alter receipts')
from replay_snapshot;
select is(pg_temp.replay_at(payload,accepted_at+interval '24 hours'),'{"reason":"stale_state"}'::jsonb,
  'DB-29 receipt retention ends at exactly 24 hours while the original result is retained')
from room_replays where cause='forfeit';
select is(api.get_result(pg_temp.payload(match_id))->>'reason','ok',
  'DB-29 expired admission receipt does not remove retained result access') from room_replays where cause='forfeit';

-- Use the same receipt with a synthetic earlier result expiry to isolate the result ACL.
update app_private.matches m set expires_at=s.accepted_at+interval '23 hours'
from room_replays s where m.id=s.match_id and s.cause='system_failure';
select is(pg_temp.replay_at(payload,accepted_at+interval '23 hours'),'{"reason":"stale_state"}'::jsonb,
  'DB-29 result ACL expiry denies replay while the receipt is still within retention')
from room_replays where cause='system_failure';
select app_private.prune_expired(accepted_at+interval '24 hours 1 minute') from room_replays where cause='forfeit';
select ok(not exists(select from app_private.command_receipts where operation_id=(s.payload->>'operationId')::uuid)
  and not exists(select from app_private.rooms where id=s.room_id)
  and api.get_result(pg_temp.payload(s.match_id))->>'reason'='ok',
  'DB-29 cleanup removes the expired receipt and closed room while preserving the authorized result')
from room_replays s where s.cause='forfeit';

create function pg_temp.missed_join_reasons(at_time timestamptz) returns text[]
language plpgsql as $$
declare reasons text[] := array[]::text[];
begin
  perform pg_temp.be('full');
  for n in 1..11 loop
    reasons := array_append(reasons,app_private.spectator_command('join_spectator',1,1,gen_random_uuid(),
      gen_random_uuid(),null,gen_random_uuid(),false,at_time)->>'reason');
  end loop;
  return reasons;
end
$$;
select is(pg_temp.missed_join_reasons(clock_timestamp()),array_fill('not_found'::text,array[10])||'rate_limited'::text,
  'DB-11 failed spectator admissions count in the existing admission window');
select is(api.get_participation('{"bindingGeneration":1}')->>'reason','ok','DB-11 admission limit permits existing state reads');

-- A test-only failure at the notification boundary cannot roll back a command.
create or replace function app_private.enqueue_refresh(destination text) returns void
language plpgsql volatile set search_path='' as $$
begin
  raise exception 'synthetic refresh failure';
end
$$;
select pg_temp.be('a');
select is(api.join_random(jsonb_build_object('bindingGeneration',1,'participationGeneration',
  (select participation_generation from app_private.accounts where id=pg_temp.account('a')),
  'operationId',gen_random_uuid()))#>>'{participation,state}','waiting_random',
  'DB-39 enqueue failure leaves the new wait committed within the transaction');

select * from finish();
rollback;
