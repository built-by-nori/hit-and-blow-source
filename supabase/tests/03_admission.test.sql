begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, pg_catalog;
select no_plan();

create function pg_temp.auth_id(n integer) returns uuid language sql immutable
return ('12000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid;
create function pg_temp.account_id(n integer) returns uuid language sql immutable
return ('22000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid;
create function pg_temp.as_user(n integer) returns void language sql
as $$
  select set_config('request.jwt.claims', jsonb_build_object(
    'sub', pg_temp.auth_id(n), 'role', 'authenticated', 'is_anonymous', true)::text, true)
$$;

insert into auth.users (id, is_anonymous) select pg_temp.auth_id(n), true from generate_series(1,67) n;
insert into app_private.accounts (id, public_user_id, registered_at)
select pg_temp.account_id(n), case when n <> 66 then 'Fixture' || n end,
  case when n <> 66 then clock_timestamp() end from generate_series(1,66) n;
insert into app_private.auth_bindings (auth_user_id, account_id)
select pg_temp.auth_id(n), pg_temp.account_id(case n when 67 then 1 else n end) from generate_series(1,67) n;

create function pg_temp.command_input(n integer, operation uuid default gen_random_uuid()) returns jsonb
language sql stable as $$
  select jsonb_build_object('bindingGeneration',1,'operationId',operation,'participationGeneration',a.participation_generation)
  from app_private.accounts a where id = pg_temp.account_id(case n when 67 then 1 else n end)
$$;

create temporary table samples (label text primary key, response jsonb);
grant all on samples to authenticated;
select pg_temp.as_user(66);
set local role authenticated;
insert into samples values ('unregistered', api.create_room('{"bindingGeneration":1,"participationGeneration":1,"operationId":"12000000-0000-4000-8000-000000000066"}'));
reset role;
select is((select response->>'reason' from samples where label='unregistered'),
  'registration_required', 'DB-01 unregistered subject cannot create a room');
select ok(not has_function_privilege('anon','api.join_room(jsonb)','EXECUTE')
  and not has_table_privilege('authenticated','app_private.rooms','SELECT'), 'DB-09 admission is authenticated and tables are private');

create function pg_temp.set_limit(new_limit integer) returns api.reason_code language plpgsql as $$
declare result api.reason_code;
begin
  set local role app_operator;
  result := app_private.set_admission_limit(new_limit);
  reset role;
  return result;
end;
$$;

create function pg_temp.reset_admission() returns void language plpgsql as $$
begin
  delete from app_private.active_participations;
  delete from app_private.wait_notices;
  delete from app_private.random_waits;
  delete from app_private.rooms;
  delete from app_private.matches;
  delete from app_private.command_receipts;
  delete from app_private.rate_limits;
  update app_private.accounts set participation_generation = 1, last_random_opponent_id = null;
  perform pg_temp.set_limit(50);
end;
$$;

select pg_temp.as_user(1);
insert into samples values ('room_input', pg_temp.command_input(1));
insert into samples select 'room', api.create_room(response) from samples where label = 'room_input';
select ok((select response#>>'{participation,code}' ~ '^[2-9A-HJ-KM-NP-Z]{6}$' from samples where label='room'),
  'DB-12 generated code uses the approved alphabet');
select is(app_private.normalized_room_code(E' \tab2xy9\r\n'), 'AB2XY9', 'DB-12 normalizes whitespace and ASCII lowercase');
select is(app_private.room_code_from_bytes(decode('001e1ff7f8ff00','hex')), '2Z2Z2', 'DB-12 alphabet endpoints and rejection at 248');
select is(api.join_room(pg_temp.command_input(1) || '{"code":"A0OOX1"}')->>'reason',
  'invalid_input', 'DB-12 invalid code characters are rejected');
select is(api.join_room(pg_temp.command_input(1) || '{"code":"ABC"}')->>'reason',
  'invalid_input', 'DB-12 invalid code length is rejected');
select is(api.join_random(pg_temp.command_input(1) || '{"acceptedAt":"2026-12-06T10:00:00Z"}')->>'reason',
  'invalid_input', 'DB-10 clients cannot select acceptance time');
select is(api.join_random(pg_temp.command_input(1) || '{"bindingGeneration":2}')->>'reason',
  'stale_binding', 'DB-09 old binding generation rejected');

select pg_temp.as_user(67);
select is(api.create_room(pg_temp.command_input(67))#>>'{participation,id}',
  (select response#>>'{participation,id}' from samples where label = 'room'),
  'DB-12 DB-17 second binding resumes the same waiting room');
select is(api.join_random(pg_temp.command_input(67))->>'reason', 'stale_state', 'DB-17 another target cannot acquire an extra slot');

select pg_temp.as_user(2);
select is(api.join_room(pg_temp.command_input(2) || '{"code":"ZZZZZZ"}')->>'reason', 'not_found', 'DB-12 valid but missing code');
insert into samples select 'join_input', pg_temp.command_input(2) ||
  jsonb_build_object('code', E'\t ' || lower(response#>>'{participation,code}') || ' ') from samples where label='room';
insert into app_private.active_participations (account_id, role, room_id, joined_at)
select pg_temp.account_id(n), 'spectator', (response#>>'{participation,waitId}')::uuid, clock_timestamp()
from samples cross join generate_series(3,7) n where label='room';
select is(app_private.admission_capacity('spectator',(select (response#>>'{participation,waitId}')::uuid from samples where label='room'),null)::text,
  'full', 'DB-16 five waiting room spectator slots use the same limit helper');
select pg_temp.as_user(3);
select is((select api.cancel_wait(pg_temp.command_input(3) || jsonb_build_object('waitId',response#>>'{participation,waitId}',
  'confirmed',true))->>'reason' from samples where label='room'),'stale_state','DB-09 room spectator cannot cancel the host wait');
select pg_temp.as_user(2);


insert into samples select 'joined', api.join_room(response) from samples where label='join_input';
select is((select response#>>'{participation,state}' from samples where label='joined'), 'setup', 'DB-15 room starts setup on joining');
select is((select count(*) from app_private.matches), 1::bigint, 'DB-15 exactly one room match');
select is((select deadline_at - phase_started_at from app_private.matches), interval '60 seconds', 'DB-15 setting timer starts immediately');
select is((select count(*) from app_private.match_players), 2::bigint, 'DB-15 exactly two equal players');
select ok((select bool_and(room_id is null and match_id is not null) and count(*) = 5
  from app_private.active_participations where role='spectator'), 'DB-15 existing room spectators move with the players');
select ok((select (response->'participation') ? 'first' is false and (response->'participation') ? 'secret' is false
  from samples where label='joined'), 'DB-09 setup projection excludes internal selection and secrets');
select is((select api.join_room(response)#>>'{participation,matchId}' from samples where label='join_input'),
  (select response#>>'{participation,matchId}' from samples where label='joined'), 'DB-29 accepted admission retries the same match');
select is((select api.join_room(response || '{"code":"AAAAAA"}')->>'reason' from samples where label='join_input'),
  'operation_conflict', 'DB-29 same ID with changed normalized code is rejected');

select pg_temp.as_user(8);
select is((select api.join_room(pg_temp.command_input(8) || jsonb_build_object('code',response#>>'{participation,code}'))->>'reason'
  from samples where label='room'), 'full', 'DB-12 a third player cannot join');
select pg_temp.as_user(1);
select is((select api.cancel_wait(pg_temp.command_input(1) || jsonb_build_object('waitId',response#>>'{participation,waitId}','confirmed',true))->>'reason'
  from samples where label='room'), 'stale_state', 'DB-18 formation first rejects old cancellation');
select is((select api.create_room(response)#>>'{participation,state}' from samples where label='room_input'),
  'setup', 'DB-29 host receipt resolves the moved slot');
select is((select api.join_random(response)->>'reason' from samples where label='room_input'),
  'operation_conflict', 'DB-29 receipt cannot change kind');

create function pg_temp.seed_wait(n integer, at_time timestamptz) returns void language plpgsql as $$
declare wait_id uuid;
begin
  insert into app_private.random_waits (account_id, expires_at) values (pg_temp.account_id(n),at_time+interval '5 minutes')
  returning id into wait_id;
  insert into app_private.active_participations (account_id, role, random_wait_id, joined_at)
  values (pg_temp.account_id(n),'player',wait_id,at_time);
  update app_private.accounts set participation_generation = participation_generation+1 where id=pg_temp.account_id(n);
end;
$$;

create function pg_temp.deadline_matrix() returns setof text language plpgsql as $$
declare
  fixed_at timestamptz := '2026-12-06 10:00:00+00';
  offset_ms integer;
  test_mode text;
  reply jsonb;
  room app_private.rooms;
  expected text;
begin
  foreach test_mode in array array['room','random'] loop
    foreach offset_ms in array array[-1,0,1] loop
      perform pg_temp.reset_admission();
      perform app_private.lock_admission();
      if test_mode='room' then
        room := app_private.create_wait_room(pg_temp.account_id(1),fixed_at,'ABC234');
        perform app_private.acquire_participation(pg_temp.account_id(1),'player',room.id,null,null,fixed_at);
        perform pg_temp.as_user(2);
        reply := app_private.admit('join_room',1,1,gen_random_uuid(),room.code,null,
          fixed_at+interval '10 minutes'+offset_ms*interval '1 ms');
      else
        perform pg_temp.seed_wait(1,fixed_at);
        perform pg_temp.as_user(2);
        reply := app_private.admit('join_random',1,1,gen_random_uuid(),null,null,
          fixed_at+interval '5 minutes'+offset_ms*interval '1 ms');
      end if;
      expected := case when offset_ms=-1 then 'setup' when test_mode='room' then 'expired' else 'waiting_random' end;
      return next is(coalesce(reply#>>'{participation,state}',reply->>'reason'),expected,
        format('DB-13 %s deadline offset %s ms',test_mode,offset_ms));
      if offset_ms>=0 then
        return next ok(not exists(select from app_private.matches) and exists(select from app_private.wait_notices
          where account_id=pg_temp.account_id(1) and reason='expired'),
          'DB-13 expiry records notice without a match');
      end if;
    end loop;
  end loop;
end;
$$;
select * from pg_temp.deadline_matrix();

select pg_temp.reset_admission();
select app_private.lock_admission();
select is((app_private.create_wait_room(pg_temp.account_id(1),clock_timestamp(),'ABC234')).code,'ABC234','DB-12 code fixture is accepted');
select isnt((app_private.create_wait_room(pg_temp.account_id(2),clock_timestamp(),'ABC234')).code,'ABC234',
  'DB-12 live code conflict regenerates');
select pg_temp.reset_admission();

create function pg_temp.cancellation_matrix() returns setof text language plpgsql as $$
declare command text;
declare entry jsonb;
declare cancel_payload jsonb;
declare wait_ref uuid;
declare code text;
declare reply jsonb;
begin
  foreach command in array array['room','random'] loop
    perform pg_temp.reset_admission();
    perform pg_temp.as_user(1);
    entry := pg_temp.command_input(1);
    reply := case command when 'room' then api.create_room(entry) else api.join_random(entry) end;
    wait_ref := (reply#>>'{participation,waitId}')::uuid;
    code := reply#>>'{participation,code}';
    if command='room' then
      insert into app_private.active_participations (account_id,role,room_id,joined_at)
      values(pg_temp.account_id(3),'spectator',wait_ref,clock_timestamp());
    end if;
    cancel_payload := pg_temp.command_input(1) || jsonb_build_object('waitId',wait_ref,'confirmed',true);
    return next is(api.cancel_wait(cancel_payload || '{"confirmed":false}')->>'reason','invalid_input',
      'DB-10 DB-13 cancellation requires confirmation');
    return next is(api.cancel_wait(cancel_payload)#>>'{participation,endReason}','cancelled',
      'DB-13 cancellation publishes ' || command || ' notice');
    return next is(api.cancel_wait(cancel_payload)#>>'{participation,endReason}','cancelled', 'DB-29 exact cancel replay');
    return next ok(not exists(select from app_private.active_participations) and not exists(select from app_private.matches),
      'DB-13 cancellation releases every waiting slot without creating a match');
    perform pg_temp.as_user(2);
    reply := case command when 'room' then api.join_room(pg_temp.command_input(2)||jsonb_build_object('code',code))
      else api.join_random(pg_temp.command_input(2)) end;
    return next ok(not exists(select from app_private.matches),'DB-18 cancellation first prevents old formation');
    perform pg_temp.as_user(1);
    delete from app_private.command_receipts where account_id=pg_temp.account_id(1);
    reply := case command when 'room' then api.create_room(entry) else api.join_random(entry) end;
    return next is(reply->>'reason','stale_state','DB-18 dropping a receipt does not permit an old participation generation');
    return next is(api.cancel_wait(pg_temp.command_input(1)||jsonb_build_object('waitId',wait_ref,'confirmed',true))->>'reason',
      'stale_state','DB-18 old wait reference cannot affect a future slot');
    reply := case command when 'room' then api.create_room(pg_temp.command_input(1)) else api.join_random(pg_temp.command_input(1)) end;
    return next is(reply#>>'{participation,state}',case command when 'room' then 'waiting_room' else 'setup' end,
      'DB-13 explicit new request can participate after cancellation: ' || command);

  end loop;
end;
$$;
select * from pg_temp.cancellation_matrix();

select pg_temp.reset_admission();
select pg_temp.as_user(1);
insert into samples values('capacity_entry',pg_temp.command_input(1));
insert into samples select 'capacity_room', api.create_room(response) from samples where label='capacity_entry';
insert into app_private.active_participations (account_id,role,room_id,joined_at)
select pg_temp.account_id(n), 'spectator', (app_private.create_wait_room(pg_temp.account_id(n),clock_timestamp())).id, clock_timestamp()
from generate_series(2,49) n;
select is((select count(*) from app_private.active_participations),49::bigint,'DB-16 fixture begins at 49 slots');
select pg_temp.as_user(50);
select is(api.join_random(pg_temp.command_input(50))#>>'{participation,state}','waiting_random','DB-16 slot 50 is allowed');
select pg_temp.as_user(51);
select is(api.join_random(pg_temp.command_input(51))->>'reason','full','DB-16 slot 51 is rejected');
select is(pg_temp.set_limit(0)::text,'ok','DB-16 limit can shrink to zero');
select pg_temp.as_user(50);
select is(api.join_random(pg_temp.command_input(50))#>>'{participation,state}','waiting_random','DB-16 existing slot resumes at limit zero');
select pg_temp.as_user(51);
select is(api.create_room(pg_temp.command_input(51))->>'reason','unavailable','DB-16 limit zero stops new intake');
select pg_temp.as_user(1);
update app_private.rate_limits set attempts=10 where subject_id=pg_temp.account_id(1) and rate_group='admission';
select is((select api.create_room(response)->>'reason' from samples where label='capacity_entry'),'ok','DB-11 DB-29 exact replay bypasses capacity and rate limits');
update app_private.rate_limits set attempts = 10 where subject_id = pg_temp.account_id(51) and rate_group='admission';
select pg_temp.as_user(51);
select is(api.join_random(pg_temp.command_input(51))->>'reason','rate_limited','DB-11 new attempts obey admission limit');
select is(api.get_participation('{"bindingGeneration":1}')->>'reason','ok','DB-11 reading own state bypasses limit');

-- The actual pair transition is used for both seeded ordering cases and end-to-end DB-55.
-- T05 will attach retained ratings. Supply differing snapshots through the
-- same lookup without defining any settlement behavior in a stage-two test.
create or replace function app_private.current_rating(actor_id uuid) returns integer
language sql stable set search_path = ''
return case right(actor_id::text,2) when '01' then 900 when '03' then 2400 else 1500 end;

create function pg_temp.random_ordering() returns setof text language plpgsql as $$
declare scenario integer;
declare fixed_at timestamptz := '2026-12-06 10:00:00+00';
declare matched uuid;
declare expected integer;
begin
  for scenario in 1..3 loop
    perform pg_temp.reset_admission();
    perform app_private.lock_admission();
    perform pg_temp.seed_wait(5,fixed_at-interval '5 minutes');
    perform pg_temp.seed_wait(1,fixed_at-interval '4 seconds');
    perform pg_temp.seed_wait(2,fixed_at-interval '3 seconds');
    perform pg_temp.seed_wait(3,fixed_at-interval '2 seconds');
    if scenario=1 then
      perform pg_temp.seed_wait(4,fixed_at-interval '1 second');
      update app_private.accounts set last_random_opponent_id=pg_temp.account_id(1) where id=pg_temp.account_id(2);
      expected := 3;
    elsif scenario=2 then
      update app_private.accounts set last_random_opponent_id=pg_temp.account_id(1) where id in (pg_temp.account_id(2),pg_temp.account_id(3));
      update app_private.accounts set last_random_opponent_id=pg_temp.account_id(2) where id=pg_temp.account_id(1);
      expected := 3;
    else
      delete from app_private.active_participations where account_id=pg_temp.account_id(3);
      update app_private.accounts set last_random_opponent_id=pg_temp.account_id(2) where id=pg_temp.account_id(1);
      expected := 2;
    end if;
    perform pg_temp.set_limit(0);
    matched := app_private.pair_random(fixed_at,fixed_at+interval '1 ms',scenario<>2);
    return next ok(exists(select from app_private.match_players where match_id=matched and account_id=pg_temp.account_id(1))
      and exists(select from app_private.match_players where match_id=matched and account_id=pg_temp.account_id(expected)),
      format('DB-14 DB-16 existing slots pair at zero, priority tier %s',scenario));
    return next is((select account_id from app_private.match_players where match_id=matched and slot=1),
      pg_temp.account_id(case when scenario=2 then expected else 1 end),'DB-15 first player draw is persisted');
    return next is((select deadline_at from app_private.matches where id=matched),fixed_at+interval '60.001 seconds',
      'DB-15 setup uses transition time independently of acceptance');
    if expected=3 then
      return next is((select array_agg(rating order by rating) from app_private.match_players where match_id=matched),
        array[900,2400],'DB-14 rating gap does not exclude the eligible opponent');
    end if;
  end loop;
end;
$$;
select * from pg_temp.random_ordering();

create function pg_temp.previous_opponents() returns setof text language plpgsql as $$
declare with_history boolean;
declare anchor integer;
declare other_player integer;
declare matched uuid;
declare fixed_at timestamptz := '2026-12-06 10:00:00+00';
begin
  foreach with_history in array array[false,true] loop
    for anchor in 1..2 loop
      other_player := 3-anchor;
      perform pg_temp.reset_admission();
      perform app_private.lock_admission();
      if with_history then
        update app_private.accounts set last_random_opponent_id=pg_temp.account_id(4) where id=pg_temp.account_id(1);
        update app_private.accounts set last_random_opponent_id=pg_temp.account_id(5) where id=pg_temp.account_id(2);
      end if;
      perform pg_temp.seed_wait(1,fixed_at);
      perform pg_temp.seed_wait(2,fixed_at+interval '1 ms');
      matched := app_private.pair_random(fixed_at+interval '1 second',fixed_at+interval '2 seconds',true);
      return next ok(exists(select from app_private.matches where id=matched and state='setup')
        and (select last_random_opponent_id from app_private.accounts where id=pg_temp.account_id(1))=pg_temp.account_id(2)
        and (select last_random_opponent_id from app_private.accounts where id=pg_temp.account_id(2))=pg_temp.account_id(1),
        format('DB-55 setup saves both prior opponents, previous history %s, next anchor %s',with_history,anchor));
      -- T06 implements the actual terminal transition. Set up its resulting rows here.
      update app_private.matches set state='not_started', end_reason='setup_timeout',
        ended_at=deadline_at, expires_at=deadline_at+interval '720 hours' where id=matched;
      perform app_private.release_participations(array[pg_temp.account_id(1),pg_temp.account_id(2)]);
      perform pg_temp.seed_wait(anchor,fixed_at+interval '2 minutes');
      perform pg_temp.seed_wait(other_player,fixed_at+interval '2 minutes 1 second');
      perform pg_temp.seed_wait(3,fixed_at+interval '2 minutes 2 seconds');
      matched := app_private.pair_random(fixed_at+interval '3 minutes',fixed_at+interval '3 minutes',true);
      return next ok(exists(select from app_private.match_players where match_id=matched and account_id=pg_temp.account_id(3))
        and exists(select from app_private.match_players where match_id=matched and account_id=pg_temp.account_id(anchor))
        and (select last_random_opponent_id from app_private.accounts where id=pg_temp.account_id(anchor))=pg_temp.account_id(3)
        and (select last_random_opponent_id from app_private.accounts where id=pg_temp.account_id(3))=pg_temp.account_id(anchor)
        and (select last_random_opponent_id from app_private.accounts where id=pg_temp.account_id(other_player))=pg_temp.account_id(anchor),
        format('DB-55 next pairing avoids saved opponent and leaves skipped record intact, history %s, anchor %s',with_history,anchor));
    end loop;
  end loop;
end;
$$;
select * from pg_temp.previous_opponents();
select pg_temp.reset_admission();
insert into auth.users (id,is_anonymous) values (pg_temp.auth_id(68),true);
select pg_temp.as_user(66);
insert into samples values ('role_name',api.preview_name(
  '{"bindingGeneration":1,"version":1,"adjectiveId":"jolly","animalId":"panda","roleId":"artist"}'));
select is((select api.register_name(jsonb_build_object('bindingGeneration',1,'operationId',gen_random_uuid(),'confirmed',true,
  'candidateId',response->>'candidateId'))->>'reason' from samples where label='role_name'),
  'ok','DB-02 player with a role registers through the public RPC');
insert into samples values ('random_old',api.join_random(pg_temp.command_input(66)));
select pg_temp.as_user(68);
select is(api.bootstrap()->>'reason','ok','DB-01 new player bootstraps');
insert into samples values ('no_role_name',api.preview_name(
  '{"bindingGeneration":1,"version":1,"adjectiveId":"wonderful","animalId":"fox"}'));
select is((select api.register_name(jsonb_build_object('bindingGeneration',1,'operationId',gen_random_uuid(),'confirmed',true,
  'candidateId',response->>'candidateId'))->>'reason' from samples where label='no_role_name'),
  'ok','DB-02 player without a role registers through the public RPC');
select is(api.join_random(jsonb_build_object('bindingGeneration',1,'participationGeneration',1,'operationId',gen_random_uuid()))
  #>>'{participation,state}','setup','DB-02 DB-15 both registered name forms have equal access to setup');
select pg_temp.as_user(66);
select is(api.bootstrap()#>>'{participation,state}','setup','DB-01 DB-17 bootstrap resumes the moved participation');
select is(api.bootstrap()->>'hasRecoveryKey','false','DB-01 bootstrap supplies own recovery status without requiring a key');
select is((select api.cancel_wait(pg_temp.command_input(66) || jsonb_build_object('waitId',response#>>'{participation,waitId}',
  'confirmed',true))->>'reason' from samples where label='random_old'),'stale_state','DB-18 random formation wins over old cancellation');
select pg_temp.as_user(9);
select is(api.get_participation('{"bindingGeneration":1}')#>>'{participation,state}','none','DB-09 nonparticipant receives no setup reference');

select pg_temp.reset_admission();
select pg_temp.as_user(1);
insert into samples values ('timeout_room',api.create_room(pg_temp.command_input(1)));
update app_private.rooms set wait_expires_at=clock_timestamp()-interval '1 second' where host_account_id=pg_temp.account_id(1);
insert into app_private.active_participations (account_id,role,room_id,joined_at)
select pg_temp.account_id(2),'spectator',id,clock_timestamp() from app_private.rooms where host_account_id=pg_temp.account_id(1);
select ok(exists(select from cron.job where jobname='hit-and-blow-match-maintenance' and schedule='5 seconds'
  and command='select app_private.maintain_match_clock()'),
  'DB-13 waiting maintenance is scheduled independent of clients');
select app_private.maintain_match_clock();
select ok(not exists(select from app_private.active_participations)
  and (select count(*) from app_private.wait_notices where reason='expired')=2,
  'DB-13 room expiry frees both player and spectator slots and leaves notices');
select is(api.get_participation('{"bindingGeneration":1}')#>>'{participation,endReason}','expired','DB-13 expiry notice is owner-visible');
update app_private.wait_notices set ended_at=clock_timestamp()-interval '25 hours',expires_at=clock_timestamp()-interval '1 hour';
select is(api.get_participation('{"bindingGeneration":1}')#>>'{participation,state}','none','DB-13 expired notices no longer project');
select is(pg_temp.set_limit(1)::text,'ok','DB-16 operation limit can shrink to a nonzero value');
select is(api.create_room(pg_temp.command_input(1))#>>'{participation,state}','waiting_room','DB-16 explicit retry takes a freed slot');
select pg_temp.as_user(3);
select is(api.join_random(pg_temp.command_input(3))->>'reason','full','DB-16 new intake respects a lower nonzero cap');

select * from finish();
rollback;
