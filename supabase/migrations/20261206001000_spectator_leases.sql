alter table app_private.rooms add column state_version bigint not null default 1;
alter table app_private.command_receipts
  add column connection_id uuid,
  add column spectator_room_code text check (spectator_room_code is null or operation_kind='join_spectator');

create table app_private.rematch_offers (
  match_id uuid primary key references app_private.matches on delete cascade,
  deadline_at timestamptz not null,
  first_wants boolean not null default false,
  second_wants boolean not null default false,
  status text not null default 'open' check (status in ('open','closed','expired','full','unavailable','started')),
  next_match_id uuid references app_private.matches on delete set null
);
create index rematch_deadline_idx on app_private.rematch_offers(deadline_at) where status='open';

create table app_private.rematch_watch (
  id uuid primary key,
  match_id uuid not null,
  account_id uuid not null,
  joined_at timestamptz not null,
  wants boolean not null default false,
  outcome text check (outcome in ('continued','full')),
  unique (match_id,account_id),
  foreign key (match_id,account_id) references app_private.result_audience on delete cascade
);
create index rematch_watch_account_idx on app_private.rematch_watch(account_id);

alter table app_private.spectator_connections
  add column ended_at timestamptz,
  add column continuation_id uuid references app_private.rematch_watch on delete cascade,
  add column active_id uuid generated always as (case when continuation_id is null then participation_id end) stored,
  add check (continuation_id is null or continuation_id=participation_id),
  add foreign key (active_id,role) references app_private.active_participations(id,role) on delete cascade,
  drop constraint spectator_connections_participation_id_role_fkey;
create index spectator_connections_active_idx on app_private.spectator_connections(active_id,role);
create index spectator_connections_continuation_idx on app_private.spectator_connections(continuation_id);

alter table app_private.rematch_offers enable row level security;
alter table app_private.rematch_watch enable row level security;
create policy app_rpc_access on app_private.rematch_offers to app_rpc using (true) with check (true);
create policy app_rpc_access on app_private.rematch_watch to app_rpc using (true) with check (true);
grant select,insert,update,delete on app_private.rematch_offers,app_private.rematch_watch to app_rpc;

-- A closed connection keeps its effective end until its scope is removed,
-- so an old ID cannot revive itself or close a newer connection.
create function app_private.spectator_until(scope_id uuid, fallback timestamptz) returns timestamptz
language sql stable set search_path=''
as $$
  select coalesce(max(least(c.expires_at,c.ended_at)),fallback) + interval '30 seconds'
  from app_private.spectator_connections c
  join app_private.auth_bindings b on (b.auth_user_id,b.generation)=(c.auth_user_id,c.binding_generation)
  where c.participation_id=scope_id
$$;

create function app_private.touch_spectator(
  scope_id uuid, continuation boolean, conn uuid, auth_id uuid, generation integer,
  at_time timestamptz, disconnect boolean, allow_new boolean
) returns api.reason_code
language plpgsql volatile set search_path=''
as $$
declare existing app_private.spectator_connections;
begin
  select * into existing from app_private.spectator_connections
    where participation_id=scope_id and connection_id=conn;
  if found then
    if (existing.auth_user_id,existing.binding_generation) is distinct from (auth_id,generation) then
      return 'forbidden';
    end if;
    if disconnect then
      update app_private.spectator_connections set ended_at=at_time
        where participation_id=scope_id and connection_id=conn and ended_at is null and at_time<expires_at;
    elsif existing.ended_at is not null or at_time>=existing.expires_at then
      return 'stale_state';
    else
      update app_private.spectator_connections set last_seen_at=at_time,expires_at=at_time+interval '10 seconds'
        where participation_id=scope_id and connection_id=conn;
    end if;
  elsif allow_new and not disconnect then
    insert into app_private.spectator_connections
      (participation_id,connection_id,auth_user_id,binding_generation,last_seen_at,expires_at,continuation_id)
    values (scope_id,conn,auth_id,generation,at_time,at_time+interval '10 seconds',
      case when continuation then scope_id end);
  else
    return 'stale_state';
  end if;
  return 'ok';
end;
$$;

create function app_private.expire_spectators(at_time timestamptz) returns void
language plpgsql volatile set search_path=''
as $$
begin
  perform app_private.release_participations(array(
    select p.account_id from app_private.active_participations p
    where p.role='spectator' and app_private.spectator_until(p.id,p.absent_since)<=at_time
  ));
  delete from app_private.rematch_watch w
    where w.outcome is null and app_private.spectator_until(w.id,w.joined_at)<=at_time;
  update app_private.rematch_offers set status='expired'
    where status='open' and deadline_at<=at_time;
end;
$$;

create function app_private.close_rematch_on_departure(actor_id uuid) returns void
language plpgsql volatile set search_path=''
as $$
begin
  update app_private.rematch_offers o set status='closed'
  where o.status='open' and exists (
    select from app_private.match_players p where p.match_id=o.match_id and p.account_id=actor_id
  );
  delete from app_private.rematch_watch where account_id=actor_id;
end;
$$;

create function app_private.before_participation_insert() returns trigger
language plpgsql set search_path=''
as $$
begin
  perform app_private.close_rematch_on_departure(new.account_id);
  return new;
end;
$$;

create trigger close_old_rematch before insert on app_private.active_participations
for each row execute function app_private.before_participation_insert();

create function app_private.bump_audience_version() returns trigger
language plpgsql set search_path=''
as $$
declare p app_private.active_participations;
begin
  if tg_op='DELETE' then p := old; else p := new; end if;
  if p.role='spectator' then
    update app_private.matches set state_version=state_version+1
      where id=p.match_id and ended_at is null;
    update app_private.rooms set state_version=state_version+1
      where id=p.room_id and closed_at is null;
  end if;
  return null;
end;
$$;

create trigger bump_audience_version after insert or delete on app_private.active_participations
for each row execute function app_private.bump_audience_version();

create function app_private.link_waiting_spectator_receipts() returns trigger
language plpgsql set search_path=''
as $$
begin
  update app_private.command_receipts set match_id=new.match_id
  where account_id=new.account_id and operation_kind='join_spectator'
    and result_id=new.id and match_id is null;
  return null;
end
$$;
create trigger link_waiting_spectator_receipts after update of match_id on app_private.active_participations
for each row when (old.role='spectator' and old.room_id is not null and new.match_id is not null)
execute function app_private.link_waiting_spectator_receipts();

grant execute on function app_private.spectator_until(uuid,timestamptz),
  app_private.touch_spectator(uuid,boolean,uuid,uuid,integer,timestamptz,boolean,boolean),
  app_private.expire_spectators(timestamptz),app_private.close_rematch_on_departure(uuid) to app_rpc;

create or replace function app_private.finish_match(
  target uuid, cause app_private.match_end_reason, winner smallint, result_at timestamptz,
  confirmed_at timestamptz
) returns boolean
language plpgsql volatile set search_path = ''
as $$
declare
  terminal app_private.match_state;
  release_ids uuid[];
  first_solve integer;
  second_solve integer;
begin
  terminal := case cause when 'system_failure' then 'void'
    when 'setup_cancelled' then 'not_started' when 'setup_timeout' then 'not_started' else 'finished' end;
  update app_private.matches set state=terminal,end_reason=cause,winner_slot=winner,
    ended_at=result_at,expires_at=result_at+interval '720 hours',state_version=state_version+1
  where id=target and state in ('setup','playing');
  if not found then return false; end if;

  if terminal='finished' then
    select min(attempt_no) filter (where player_slot=1), min(attempt_no) filter (where player_slot=2)
    into first_solve,second_solve from app_private.guesses where match_id=target and hits=3;
    perform app_private.settle_match(target,first_solve,second_solve,confirmed_at);
  end if;
  if terminal='void' or confirmed_at>=result_at+interval '5 minutes' then
    update app_private.rooms set closed_at=result_at where current_match_id=target and closed_at is null;
  end if;

  insert into app_private.result_audience(match_id, account_id, admitted_at)
  select p.match_id,p.account_id,result_at from app_private.active_participations p
  where p.match_id=target and p.role='spectator' and p.joined_at<=result_at
    and coalesce(app_private.spectator_until(p.id,p.absent_since),'infinity'::timestamptz)>confirmed_at;
  insert into app_private.rematch_offers(match_id,deadline_at)
  select m.id,result_at+interval '5 minutes'
  from app_private.matches m join app_private.rooms r on r.current_match_id=m.id
  where m.id=target and r.closed_at is null and terminal<>'void'
    and confirmed_at<result_at+interval '5 minutes';
  if found then
    insert into app_private.rematch_watch(id,match_id,account_id,joined_at)
    select p.id,target,p.account_id,p.joined_at
    from app_private.active_participations p
    join app_private.result_audience a on (a.match_id,a.account_id)=(p.match_id,p.account_id)
    where p.match_id=target;
    update app_private.spectator_connections c set continuation_id=c.participation_id
      from app_private.rematch_watch w where w.match_id=target and w.id=c.participation_id;
  end if;
  select array_agg(account_id order by account_id) into release_ids
  from app_private.active_participations where match_id=target;
  update app_private.accounts set last_ended_match_id=target
  where id in (select account_id from app_private.result_audience where match_id=target
    union select account_id from app_private.match_players where match_id=target);
  perform app_private.release_participations(release_ids);
  return true;
end;
$$;

create or replace function app_private.maintain_waits_at(at_time timestamptz, synthetic_transition timestamptz default null) returns void
language plpgsql volatile set search_path = ''
as $$
begin
  perform app_private.expire_spectators(at_time);
  perform app_private.expire_waits(at_time);
  perform app_private.pair_random(at_time,synthetic_transition);
  delete from app_private.wait_notices where expires_at<=at_time;
  delete from app_private.command_receipts
  where admission_generation is not null and accepted_at<=at_time-interval '24 hours';
  delete from app_private.rooms where closed_at<=at_time-interval '24 hours';
end;
$$;

create or replace function app_private.admit(
  command app_private.admission_command, expected_binding integer, expected_participation integer,
  operation uuid, normalized_code text, wait_ref uuid, observed_at timestamptz default null
) returns jsonb
language plpgsql volatile set search_path = ''
as $$
declare
  actor record;
  at_time timestamptz;
  decision api.reason_code;
  current_slot app_private.active_participations;
  room app_private.rooms;
  previous app_private.command_receipts;
  receipt_target uuid;
  result_ref uuid;
  current_generation integer;
begin
  select * into actor from app_private.current_actor(expected_binding, true);
  if actor.reason <> 'ok' then return app_private.rpc_result(actor.reason); end if;
  at_time := app_private.lock_admission();
  at_time := coalesce(observed_at, at_time);
  select * into actor from app_private.lock_actor(expected_binding, true);
  if actor.reason <> 'ok' then return app_private.rpc_result(actor.reason); end if;
  perform app_private.lock_accounts(array(
    select account_id from app_private.active_participations union select actor.account_id
  ));
  perform app_private.expire_spectators(at_time);
  perform app_private.expire_waits(at_time);

  select participation_generation into current_generation from app_private.accounts where id=actor.account_id;
  select * into current_slot from app_private.active_participations where account_id = actor.account_id;
  select * into previous from app_private.command_receipts
  where account_id = actor.account_id and operation_id = operation;
  if found and (
    previous.admission_generation is null or at_time < previous.accepted_at + interval '24 hours'
  ) then
    select r.reason into decision from app_private.find_command_receipt(
      actor.account_id, actor.auth_user_id, expected_binding, operation, command::text,
      case command when 'cancel_wait' then wait_ref when 'join_random' then wait_ref when 'join_room' then (
        select id from app_private.rooms where id = previous.target_id and code = normalized_code
      ) else null end) r;
    if decision <> 'ok' or previous.admission_generation is distinct from expected_participation then
      return app_private.rpc_result('operation_conflict');
    end if;
    if command='join_random' and wait_ref is not null and
      app_private.result_match_role(actor.account_id,wait_ref,at_time) is distinct from 'player'
      then return app_private.rpc_result('stale_state'); end if;
    if command = 'cancel_wait' then
      if current_generation <> expected_participation + 1 or not exists (
        select from app_private.wait_notices where account_id = actor.account_id and wait_id = wait_ref
          and reason = 'cancelled' and expires_at > at_time
      ) then return app_private.rpc_result('stale_state'); end if;
    elsif current_slot.id is distinct from previous.result_id then
      return app_private.rpc_result('stale_state');
    end if;
    return app_private.rpc_result('ok') || app_private.participation_view(actor.account_id,coalesce(observed_at,clock_timestamp()));
  end if;
  if expected_participation is distinct from current_generation then
    if command = 'cancel_wait' and exists (
      select from app_private.wait_notices where account_id = actor.account_id and wait_id = wait_ref
        and reason = 'expired' and expires_at > at_time
    ) then return app_private.rpc_result('expired'); end if;
    return app_private.rpc_result('stale_state');
  end if;

  if command='join_random' and wait_ref is not null and (
    app_private.result_match_role(actor.account_id,wait_ref,at_time) is distinct from 'player'
    or not exists (select from app_private.matches where id=wait_ref and mode='random' and state in ('finished','not_started'))
  ) then
    decision := app_private.take_rate_limit('admission',actor.auth_user_id,actor.account_id,at_time);
    return app_private.rpc_result(case when decision='ok' then 'forbidden'::api.reason_code else decision end);
  end if;

  if command = 'join_room' then
    select * into room from app_private.rooms where code = normalized_code and closed_at is null;
  end if;
  if current_slot.id is not null and command <> 'cancel_wait' then
    if current_slot.role = 'player' and (
      (command = 'join_random' and (current_slot.random_wait_id is not null or exists (
        select from app_private.matches where id = current_slot.match_id and mode = 'random')))
      or (command = 'create_room' and exists (select from app_private.rooms r where r.host_account_id = actor.account_id
        and r.closed_at is null and (r.id = current_slot.room_id or r.current_match_id = current_slot.match_id)))
      or (command = 'join_room' and room.id is not null
        and (room.id = current_slot.room_id or room.current_match_id = current_slot.match_id))
    ) then
      return app_private.rpc_result('ok') || app_private.participation_view(actor.account_id,coalesce(observed_at,clock_timestamp()));
    end if;
    return app_private.rpc_result('stale_state');
  end if;

  decision := app_private.take_rate_limit('admission',actor.auth_user_id,actor.account_id,at_time);
  if decision <> 'ok' then return app_private.rpc_result(decision); end if;
  if command = 'cancel_wait' then
    if current_slot.role is distinct from 'player' or wait_ref is distinct from coalesce(current_slot.room_id,current_slot.random_wait_id) then
      return app_private.rpc_result('stale_state');
    end if;
    receipt_target := wait_ref;
    perform app_private.end_wait(wait_ref,case when current_slot.room_id is null
      then 'random'::app_private.match_mode else 'room'::app_private.match_mode end,'cancelled',at_time);
    result_ref := wait_ref;
  else
    if command = 'join_room' then
      if room.id is null then
        if exists (select from app_private.rooms where code = normalized_code and close_reason = 'expired'
          and at_time < closed_at + interval '24 hours') then return app_private.rpc_result('expired'); end if;
        return app_private.rpc_result('not_found');
      end if;
      if room.current_match_id is not null or not exists (
        select from app_private.active_participations where room_id = room.id and account_id = room.host_account_id and role = 'player'
      ) then return app_private.rpc_result('full'); end if;
    end if;
    decision := app_private.admission_capacity('player',null,null);
    if decision <> 'ok' then return app_private.rpc_result(decision); end if;

    case command
      when 'create_room' then
        room := app_private.create_wait_room(actor.account_id,at_time);
        result_ref := app_private.acquire_participation(actor.account_id,'player',room.id,null,null,at_time);
      when 'join_room' then
        receipt_target := room.id;
        result_ref := app_private.acquire_participation(actor.account_id,'player',room.id,null,null,at_time);
        perform app_private.start_setup('room',room.id,room.host_account_id,actor.account_id);
      when 'join_random' then
        receipt_target := wait_ref;
        insert into app_private.random_waits (account_id,expires_at)
        values (actor.account_id,at_time+interval '5 minutes') returning id into wait_ref;
        result_ref := app_private.acquire_participation(actor.account_id,'player',null,wait_ref,null,at_time);
        perform app_private.pair_random(at_time);
    end case;
  end if;
  insert into app_private.command_receipts (account_id,operation_id,auth_user_id,binding_generation,
    operation_kind,target_id,result_id,accepted_at,admission_generation)
  values (actor.account_id,operation,actor.auth_user_id,expected_binding,command::text,
    receipt_target,result_ref,at_time,expected_participation);
  return app_private.rpc_result('ok') || app_private.participation_view(actor.account_id,coalesce(observed_at,clock_timestamp()));
end;
$$;


create or replace function app_private.admission_rpc(command app_private.admission_command, payload jsonb) returns jsonb
language plpgsql volatile set search_path = ''
as $$
declare
  expected_binding integer := app_private.rpc_generation(payload->'bindingGeneration');
  expected_participation integer := app_private.rpc_generation(payload->'participationGeneration');
  operation uuid := app_private.rpc_uuid(payload->>'operationId');
  code text;
  wait_ref uuid := app_private.rpc_uuid(payload->>'waitId');
  keys text[] := array['bindingGeneration','participationGeneration','operationId'] ||
    case command when 'join_room' then array['code'] when 'cancel_wait' then array['waitId','confirmed'] when 'join_random' then array['resultId'] else array[]::text[] end;
begin
  perform app_private.no_store();
  if not app_private.rpc_payload(payload,512,keys) or expected_binding is null or expected_participation is null or operation is null then
    return app_private.rpc_result('invalid_input');
  end if;
  if command='join_random' and payload?'resultId' then
    wait_ref := app_private.rpc_uuid(payload->>'resultId');
    if wait_ref is null then return app_private.rpc_result('invalid_input'); end if;
  elsif command = 'join_room' then
    code := app_private.normalized_room_code(payload->>'code');
    if code is null or jsonb_typeof(payload->'code') is distinct from 'string' then
      return app_private.rpc_result('invalid_input');
    end if;
  elsif command = 'cancel_wait' and (wait_ref is null or payload->'confirmed' is distinct from 'true'::jsonb) then
    return app_private.rpc_result('invalid_input');
  end if;
  return app_private.admit(command,expected_binding,expected_participation,operation,code,wait_ref);
exception when others then return app_private.rpc_result('internal_error');
end;
$$;
