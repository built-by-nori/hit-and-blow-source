create type app_private.wait_end_reason as enum ('cancelled', 'expired');
create type app_private.admission_command as enum ('create_room', 'join_room', 'join_random', 'cancel_wait');

create table app_private.rooms (
  id uuid primary key default gen_random_uuid(),
  code text collate "C" not null check (code ~ '^[2-9A-HJ-KM-NP-Z]{6}$'),
  host_account_id uuid not null references app_private.accounts,
  wait_expires_at timestamptz not null,
  current_match_id uuid references app_private.matches on delete set null,
  closed_at timestamptz,
  close_reason app_private.wait_end_reason,
  check (close_reason is null or closed_at is not null)
);
create unique index rooms_live_code_idx on app_private.rooms(code) where closed_at is null;
create index rooms_expired_code_idx on app_private.rooms(code,closed_at) where closed_at is not null;
create index rooms_wait_deadline_idx on app_private.rooms(wait_expires_at,id)
  where closed_at is null and current_match_id is null;
create index rooms_closed_idx on app_private.rooms(closed_at,id) where closed_at is not null;

create table app_private.random_waits (
  id uuid primary key default gen_random_uuid(),
  account_id uuid not null unique references app_private.accounts,
  queue_order bigint generated always as identity unique,
  expires_at timestamptz not null,
  unique (id, account_id)
);
create index random_wait_deadline_idx on app_private.random_waits(expires_at,id);

create table app_private.wait_notices (
  account_id uuid primary key references app_private.accounts,
  wait_id uuid not null,
  mode app_private.match_mode not null,
  reason app_private.wait_end_reason not null,
  ended_at timestamptz not null,
  expires_at timestamptz not null check (expires_at > ended_at)
);
create index wait_notices_expiry_idx on app_private.wait_notices(expires_at);

alter table app_private.matches
  add foreign key (room_id) references app_private.rooms on delete set null;
alter table app_private.active_participations
  add foreign key (room_id) references app_private.rooms,
  add foreign key (random_wait_id, account_id) references app_private.random_waits (id, account_id);
alter table app_private.command_receipts
  add column admission_generation integer check (admission_generation > 0);

alter table app_private.rooms enable row level security;
alter table app_private.random_waits enable row level security;
alter table app_private.wait_notices enable row level security;
create policy app_rpc_access on app_private.rooms to app_rpc using (true) with check (true);
create policy app_rpc_access on app_private.random_waits to app_rpc using (true) with check (true);
create policy app_rpc_access on app_private.wait_notices to app_rpc using (true) with check (true);
grant select, insert, update, delete on app_private.rooms, app_private.random_waits, app_private.wait_notices to app_rpc;

create function app_private.normalized_room_code(raw_code text) returns text
language sql immutable set search_path = ''
as $$
  select case when value collate "C" ~ '^[2-9A-HJ-KM-NP-Za-hj-km-np-z]{6}$' then upper(value collate "C") end
  from (select regexp_replace(raw_code collate "C", '^[[:space:]]+|[[:space:]]+$', '', 'g') value) normalized
$$;

create function app_private.room_code_from_bytes(random_bytes bytea) returns text
language sql immutable strict set search_path = ''
as $$
  select coalesce(string_agg(substr('23456789ABCDEFGHJKMNPQRSTUVWXYZ', byte % 31 + 1, 1), '' order by idx),'')
  from (select idx, get_byte(random_bytes, idx) byte from generate_series(0,octet_length(random_bytes)-1) idx) bytes
  where byte < 248
$$;

create function app_private.create_wait_room(host_id uuid, transition_at timestamptz, initial_code text default null)
returns app_private.rooms
language plpgsql volatile set search_path = ''
as $$
declare
  room app_private.rooms;
  code_candidate text := initial_code;
begin
  loop
    if code_candidate is null then
      code_candidate := left(app_private.room_code_from_bytes(app_private.secure_bytes(12)),6);
      if length(code_candidate) < 6 then
        code_candidate := null;
        continue;
      end if;
    end if;
    insert into app_private.rooms (host_account_id, code, wait_expires_at)
    values (host_id, code_candidate, transition_at + interval '10 minutes')
    on conflict (code) where closed_at is null do nothing returning * into room;
    if found then return room; end if;
    code_candidate := null;
  end loop;
end;
$$;

-- The caller holds the admission guard. Lock the waiting accounts in a single
-- deterministic pass before touching their rooms or waits.
create function app_private.lock_wait_accounts(extra_account uuid default null) returns void
language sql volatile set search_path = ''
as $$
  select app_private.lock_accounts(array(
    select account_id from app_private.active_participations where room_id is not null or random_wait_id is not null
    union select extra_account
  ))
$$;

create function app_private.admission_capacity(
  requested_role app_private.participation_role, target_room uuid, target_match uuid
) returns api.reason_code
language plpgsql stable set search_path = ''
as $$
declare max_slots integer;
begin
  select max_participants into max_slots from app_private.admission_settings where singleton;
  if max_slots = 0 then return 'unavailable'; end if;
  if (select count(*) from app_private.active_participations) >= max_slots then return 'full'; end if;
  if requested_role = 'spectator' and (
    select count(*) from app_private.active_participations p
    where p.role = 'spectator' and (p.room_id = target_room or p.match_id = target_match)
  ) >= 5 then return 'full'; end if;
  return 'ok';
end;
$$;

create function app_private.acquire_participation(
  actor_id uuid, requested_role app_private.participation_role, target_room uuid, target_wait uuid,
  target_match uuid, accepted_at timestamptz
) returns uuid
language plpgsql volatile set search_path = ''
as $$
declare participation_id uuid;
begin
  insert into app_private.active_participations (account_id, role, room_id, random_wait_id, match_id, joined_at)
  values (actor_id, requested_role, target_room, target_wait, target_match, accepted_at)
  returning id into participation_id;
  update app_private.accounts set participation_generation = participation_generation + 1 where id = actor_id;
  delete from app_private.wait_notices where account_id = actor_id;
  return participation_id;
end;
$$;

-- The guard and the affected account locks also protect release at match
-- termination and spectator exit. Only an actual release advances a generation.
create function app_private.release_participations(account_ids uuid[]) returns setof uuid
language sql volatile set search_path = ''
as $$
  with released as (
    delete from app_private.active_participations where account_id = any(account_ids)
    returning account_id
  )
  update app_private.accounts a set participation_generation = a.participation_generation + 1
  from released where a.id = released.account_id returning a.id
$$;

create function app_private.end_wait(
  wait_ref uuid, wait_mode app_private.match_mode, end_reason app_private.wait_end_reason, effective_at timestamptz
) returns void
language plpgsql volatile set search_path = ''
as $$
begin
  if wait_mode = 'room' then
    update app_private.rooms set closed_at = effective_at, close_reason = end_reason
    where id = wait_ref and closed_at is null and current_match_id is null;
    if not found then return; end if;
  end if;

  insert into app_private.wait_notices (account_id, wait_id, mode, reason, ended_at, expires_at)
  select id, wait_ref, wait_mode, end_reason, effective_at, effective_at + interval '24 hours'
  from app_private.release_participations(array(
    select account_id from app_private.active_participations
    where (wait_mode = 'room' and room_id = wait_ref) or (wait_mode = 'random' and random_wait_id = wait_ref)
  )) id
  on conflict (account_id) do update set
    wait_id = excluded.wait_id, mode = excluded.mode, reason = excluded.reason,
    ended_at = excluded.ended_at, expires_at = excluded.expires_at;

  if wait_mode = 'random' then
    delete from app_private.random_waits where id = wait_ref;
  end if;
end;
$$;

create function app_private.expire_waits(observed_at timestamptz) returns void
language plpgsql volatile set search_path = ''
as $$
declare expired_wait record;
begin
  for expired_wait in
    select id, wait_expires_at as deadline from app_private.rooms
    where closed_at is null and current_match_id is null and wait_expires_at <= observed_at
    order by id
  loop
    perform app_private.end_wait(expired_wait.id, 'room', 'expired', expired_wait.deadline);
  end loop;
  for expired_wait in
    select id, expires_at from app_private.random_waits where expires_at <= observed_at order by id
  loop
    perform app_private.end_wait(expired_wait.id, 'random', 'expired', expired_wait.expires_at);
  end loop;
end;
$$;

-- Replace this lookup with the retained random rating when T05 adds aggregates.
create function app_private.current_rating(actor_id uuid) returns integer
language sql stable set search_path = ''
as $$ select 1500 from app_private.accounts where id = actor_id and registered_at is not null $$;

create function app_private.start_setup(
  match_mode app_private.match_mode, target_room uuid, first_account uuid, second_account uuid,
  transition_at timestamptz default null, first_player_starts boolean default null
) returns uuid
language plpgsql volatile set search_path = ''
as $$
declare
  new_match uuid;
  first_starts boolean := coalesce(first_player_starts, get_byte(app_private.secure_bytes(1),0) < 128);
  phase_start timestamptz := coalesce(transition_at, clock_timestamp());
begin
  insert into app_private.matches (mode, room_id, state, phase_started_at, deadline_at)
  values (match_mode, target_room, 'setup', phase_start, app_private.phase_deadline('setup', phase_start))
  returning id into new_match;
  insert into app_private.match_players (match_id, slot, account_id, name_en, name_ja, rating)
  select new_match, case when (id = first_account) = first_starts then 1 else 2 end,
    id, public_user_id, coalesce(name_ja, public_user_id), app_private.current_rating(id)
  from app_private.accounts where id in (first_account, second_account);

  update app_private.active_participations set match_id = new_match, room_id = null, random_wait_id = null
  where account_id in (first_account, second_account) or room_id = target_room;
  if match_mode = 'room' then
    update app_private.rooms set current_match_id = new_match where id = target_room;
  else
    delete from app_private.random_waits where account_id in (first_account, second_account);
    update app_private.accounts
    set last_random_opponent_id = case when id = first_account then second_account else first_account end
    where id in (first_account, second_account);
  end if;
  return new_match;
end;
$$;

create function app_private.pair_random(
  accepted_at timestamptz, transition_at timestamptz default null, first_player_starts boolean default null
) returns uuid
language plpgsql volatile set search_path = ''
as $$
declare
  anchor record;
  opponent uuid;
begin
  select w.account_id, a.last_random_opponent_id into anchor
  from app_private.random_waits w
  join app_private.active_participations p on p.random_wait_id = w.id and p.account_id = w.account_id
  join app_private.accounts a on a.id = w.account_id
  where w.expires_at > accepted_at
  order by w.queue_order limit 1;
  if not found then return null; end if;

  select w.account_id into opponent
  from app_private.random_waits w
  join app_private.active_participations p on p.random_wait_id = w.id and p.account_id = w.account_id
  join app_private.accounts a on a.id = w.account_id
  where w.expires_at > accepted_at and w.account_id <> anchor.account_id
  order by case
    when anchor.last_random_opponent_id is distinct from w.account_id
      and a.last_random_opponent_id is distinct from anchor.account_id then 0
    when anchor.last_random_opponent_id is distinct from w.account_id then 1
    else 2 end,
    w.queue_order
  limit 1;
  if not found then return null; end if;

  return app_private.start_setup('random', null, anchor.account_id, opponent, transition_at, first_player_starts);
end;
$$;

create function app_private.participation_view(actor_id uuid, observed_at timestamptz) returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_build_object('participationGeneration', a.participation_generation, 'serverTime', observed_at,
    'participation', coalesce(
      case
        when p.room_id is not null and r.closed_at is null and app_private.before_deadline(observed_at,r.wait_expires_at) then
          jsonb_build_object('id', p.id, 'state','waiting_room','mode','room','role',p.role,
            'waitId',r.id,'code',r.code,'deadlineAt',r.wait_expires_at)
        when p.random_wait_id is not null and app_private.before_deadline(observed_at,w.expires_at) then
          jsonb_build_object('id',p.id,'state','waiting_random','mode','random','role',p.role,
            'waitId',w.id,'deadlineAt',w.expires_at)
        when m.id is not null and app_private.active_match_role(a.id,m.id) is not null then
          jsonb_strip_nulls(jsonb_build_object('id',p.id,'state',m.state,'mode',m.mode,'role',p.role,
            'matchId',m.id,'code',match_room.code,'deadlineAt',m.deadline_at,'version',m.state_version,
            'players',(select jsonb_agg(jsonb_build_object('nameEn',mp.name_en,'nameJa',mp.name_ja,'rating',mp.rating)
              order by mp.name_en collate "C") from app_private.match_players mp where mp.match_id = m.id),
            'spectators',(select count(*) from app_private.active_participations where match_id = m.id and role = 'spectator')))
      end,
      case when n.expires_at > observed_at then jsonb_build_object('state','wait_ended','mode',n.mode,
        'waitId',n.wait_id,'endReason',n.reason,'endedAt',n.ended_at) end,
      jsonb_build_object('state','none')))
  from app_private.accounts a
  left join app_private.active_participations p on p.account_id = a.id
  left join app_private.rooms r on r.id = p.room_id
  left join app_private.random_waits w on w.id = p.random_wait_id
  left join app_private.matches m on m.id = p.match_id
  left join app_private.rooms match_room on match_room.id = m.room_id
  left join app_private.wait_notices n on n.account_id = a.id
  where a.id = actor_id
$$;

create or replace function app_private.bootstrap_profile(actor_id uuid, current_binding integer) returns jsonb
language sql volatile set search_path = ''
as $$
  select app_private.actor_name(actor_id) || app_private.participation_view(actor_id,clock_timestamp()) ||
    jsonb_build_object('bindingGeneration',current_binding,'hasRecoveryKey',app_private.has_recovery_key(actor_id))
$$;

create function app_private.admit(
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
  perform app_private.lock_wait_accounts(actor.account_id);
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
      case command when 'cancel_wait' then wait_ref when 'join_room' then (
        select id from app_private.rooms where id = previous.target_id and code = normalized_code
      ) else null end) r;
    if decision <> 'ok' or previous.admission_generation is distinct from expected_participation then
      return app_private.rpc_result('operation_conflict');
    end if;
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

create function app_private.admission_rpc(command app_private.admission_command, payload jsonb) returns jsonb
language plpgsql volatile set search_path = ''
as $$
declare
  expected_binding integer := app_private.rpc_generation(payload->'bindingGeneration');
  expected_participation integer := app_private.rpc_generation(payload->'participationGeneration');
  operation uuid := app_private.rpc_uuid(payload->>'operationId');
  code text;
  wait_ref uuid := app_private.rpc_uuid(payload->>'waitId');
  keys text[] := array['bindingGeneration','participationGeneration','operationId'] ||
    case command when 'join_room' then array['code'] when 'cancel_wait' then array['waitId','confirmed'] else array[]::text[] end;
begin
  perform app_private.no_store();
  if not app_private.rpc_payload(payload,512,keys) or expected_binding is null or expected_participation is null or operation is null then
    return app_private.rpc_result('invalid_input');
  end if;
  if command = 'join_room' then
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

create function api.create_room(payload jsonb) returns jsonb
language sql volatile security definer set search_path = ''
return app_private.admission_rpc('create_room',payload);

create function api.join_room(payload jsonb) returns jsonb
language sql volatile security definer set search_path = ''
return app_private.admission_rpc('join_room',payload);

create function api.join_random(payload jsonb) returns jsonb
language sql volatile security definer set search_path = ''
return app_private.admission_rpc('join_random',payload);

create function api.cancel_wait(payload jsonb) returns jsonb
language sql volatile security definer set search_path = ''
return app_private.admission_rpc('cancel_wait',payload);

create function api.get_participation(payload jsonb) returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  generation integer := app_private.rpc_generation(payload->'bindingGeneration');
  actor record;
  at_time timestamptz;
begin
  perform app_private.no_store();
  if not app_private.rpc_payload(payload,128,array['bindingGeneration']) or generation is null then
    return app_private.rpc_result('invalid_input');
  end if;
  select * into actor from app_private.current_actor(generation,false);
  if actor.reason <> 'ok' then return app_private.rpc_result(actor.reason); end if;
  at_time := app_private.lock_admission();
  select * into actor from app_private.lock_actor(generation,false);
  if actor.reason <> 'ok' then return app_private.rpc_result(actor.reason); end if;
  perform app_private.lock_wait_accounts(actor.account_id);
  perform app_private.expire_waits(at_time);
  return app_private.rpc_result('ok') || app_private.participation_view(actor.account_id,clock_timestamp());
exception when others then return app_private.rpc_result('internal_error');
end;
$$;

-- T06 can call the same expiry functions from its combined Cron tick.
create function app_private.maintain_waits() returns void
language plpgsql volatile set search_path = ''
as $$
declare at_time timestamptz := app_private.lock_admission();
begin
  perform app_private.lock_wait_accounts();
  perform app_private.expire_waits(at_time);
  perform app_private.pair_random(at_time);
  delete from app_private.wait_notices where expires_at <= at_time;
  delete from app_private.command_receipts
  where admission_generation is not null and accepted_at <= at_time - interval '24 hours';
  delete from app_private.rooms where closed_at <= at_time - interval '24 hours';
end;
$$;

grant execute on function app_private.normalized_room_code(text), app_private.room_code_from_bytes(bytea),
  app_private.create_wait_room(uuid,timestamptz,text), app_private.lock_wait_accounts(uuid),
  app_private.admission_capacity(app_private.participation_role,uuid,uuid),
  app_private.acquire_participation(uuid,app_private.participation_role,uuid,uuid,uuid,timestamptz),
  app_private.release_participations(uuid[]), app_private.end_wait(uuid,app_private.match_mode,app_private.wait_end_reason,timestamptz), app_private.expire_waits(timestamptz),
  app_private.current_rating(uuid),app_private.start_setup(app_private.match_mode,uuid,uuid,uuid,timestamptz,boolean),
  app_private.pair_random(timestamptz,timestamptz,boolean),app_private.participation_view(uuid,timestamptz),
  app_private.admit(app_private.admission_command,integer,integer,uuid,text,uuid,timestamptz),
  app_private.admission_rpc(app_private.admission_command,jsonb) to app_rpc;

grant execute on function api.create_room(jsonb), api.join_room(jsonb), api.join_random(jsonb),
  api.cancel_wait(jsonb), api.get_participation(jsonb) to authenticated;
grant create on schema api to app_rpc;
alter function api.create_room(jsonb) owner to app_rpc;
alter function api.join_room(jsonb) owner to app_rpc;
alter function api.join_random(jsonb) owner to app_rpc;
alter function api.cancel_wait(jsonb) owner to app_rpc;
alter function api.get_participation(jsonb) owner to app_rpc;
revoke create on schema api from app_rpc;

-- Only the database scheduler can run this maintenance entry point.
select cron.schedule('hit-and-blow-wait-maintenance', '5 seconds', 'select app_private.maintain_waits()');
