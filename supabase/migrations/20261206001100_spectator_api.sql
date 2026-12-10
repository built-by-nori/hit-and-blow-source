create function app_private.public_match_players(target uuid) returns jsonb
language sql stable set search_path=''
as $$
  select coalesce(jsonb_agg(jsonb_build_object('slot',p.slot,'nameEn',p.name_en,'nameJa',p.name_ja,
    'rating',p.rating,'attempts',coalesce(g.attempts,0)) order by p.slot),'[]'::jsonb)
  from app_private.match_players p
  left join lateral (select max(attempt_no) attempts from app_private.guesses
    where match_id=p.match_id and player_slot=p.slot) g on true
  where p.match_id=target
$$;

create function app_private.can_watch_live(game app_private.matches, at_time timestamptz) returns boolean
language sql stable set search_path=''
as $$
  select game.ended_at is null and at_time<game.deadline_at and not exists (
    select from app_private.match_incidents i where (i.match_id,i.turn_no,i.phase_started_at)=
      (game.id,game.turn_no,game.phase_started_at) and i.confirmed_through is null
  )
$$;

create function api.public_live_matches(payload jsonb) returns jsonb
language plpgsql stable security definer set search_path=''
as $$
declare at_time timestamptz := statement_timestamp();
begin
  if not app_private.rpc_payload(payload,64,array['vacanciesOnly'])
    or (payload?'vacanciesOnly' and jsonb_typeof(payload->'vacanciesOnly')<>'boolean') then
    return app_private.rpc_result('invalid_input');
  end if;
  return app_private.rpc_result('ok') || jsonb_build_object('matches',coalesce((
    select jsonb_agg(jsonb_build_object('matchId',m.id,'startedAt',m.started_at,
      'players',app_private.public_match_players(m.id),'spectators',audience.total,'spectatorLimit',5)
      order by m.started_at desc,m.id)
    from app_private.matches m
    cross join lateral (select count(*) total from app_private.active_participations p
      where p.match_id=m.id and p.role='spectator'
        and coalesce(app_private.spectator_until(p.id,p.absent_since),'infinity'::timestamptz)>at_time) audience
    where m.mode='random' and m.state='playing' and app_private.can_watch_live(m,at_time)
      and (payload->'vacanciesOnly' is distinct from 'true'::jsonb or audience.total<5)
  ),'[]'::jsonb));
end;
$$;

create function app_private.prepare_participant(actor_id uuid, at_time timestamptz) returns void
language plpgsql volatile set search_path=''
as $$
begin
  perform app_private.lock_accounts(array(
    select account_id from app_private.active_participations union select actor_id
  ));
  perform app_private.expire_waits(at_time);
  perform app_private.expire_spectators(at_time);
end
$$;

create function app_private.observe_match(target uuid, at_time timestamptz) returns void
language plpgsql volatile set search_path=''
as $$
declare game app_private.matches;
begin
  select * into game from app_private.matches where id=target and ended_at is null for update;
  if not found or at_time<game.deadline_at then return; end if;
  perform app_private.collect_probe_results(at_time);
  perform app_private.inspect_match_deadline(game,at_time);
exception when sqlstate 'HB001' then
  perform app_private.record_match_incident(game,'inconsistent',game.phase_started_at,at_time);
end
$$;

create function app_private.spectator_command(
  kind text, generation integer, expected_participation integer, operation uuid,
  target uuid, code text, conn uuid, disconnect boolean, synthetic_time timestamptz default null
) returns jsonb
language plpgsql volatile set search_path=''
as $$
declare
  actor record;
  at_time timestamptz;
  current_slot app_private.active_participations;
  watch app_private.rematch_watch;
  previous app_private.command_receipts;
  chosen_room app_private.rooms;
  game app_private.matches;
  scope_id uuid;
  current_view jsonb;
  decision api.reason_code;
begin
  select * into actor from app_private.current_actor(generation,false);
  if actor.reason<>'ok' then return app_private.rpc_result(actor.reason); end if;
  at_time := app_private.lock_admission();
  at_time := coalesce(synthetic_time,at_time);
  select * into actor from app_private.lock_actor(generation,false);
  if actor.reason<>'ok' then return app_private.rpc_result(actor.reason); end if;
  -- An accepted operation is matched against its original input before any
  -- lookup of the current room or sweep of unrelated participation leases.
  select * into previous from app_private.command_receipts
  where account_id=actor.account_id and operation_id=operation
    and (admission_generation is null or accepted_at>at_time-interval '24 hours');
  if found then
    if (previous.auth_user_id,previous.binding_generation,previous.operation_kind,previous.admission_generation,
        previous.spectator_room_code,previous.connection_id) is distinct from
       (actor.auth_user_id,generation,kind,expected_participation,code,conn)
       or (code is null and previous.target_id is distinct from target)
      then return app_private.rpc_result('operation_conflict'); end if;
    current_view := app_private.participation_view(actor.account_id,at_time);
    if kind='join_spectator' and (current_view#>>'{participation,id}')::uuid is distinct from previous.result_id then
      if app_private.result_match_role(actor.account_id,previous.match_id,at_time) is not null then
        return app_private.rpc_result('ok') || jsonb_build_object('resultId',previous.match_id);
      end if;
      return app_private.rpc_result('stale_state');
    elsif kind='leave_spectator' and actor.participation_generation<>expected_participation+1 then
      return app_private.rpc_result('stale_state');
    end if;
    return app_private.rpc_result('ok') || current_view;
  end if;

  perform app_private.prepare_participant(actor.account_id,at_time);
  select * into current_slot from app_private.active_participations where account_id=actor.account_id;

  if kind='spectator_heartbeat' then
    if current_slot.id=target and current_slot.role='spectator' then
      decision := app_private.touch_spectator(target,false,conn,actor.auth_user_id,generation,at_time,disconnect,false);
    else
      select w.* into watch from app_private.rematch_watch w join app_private.rematch_offers o using(match_id)
      where w.id=target and w.account_id=actor.account_id and o.status='open';
      if watch.id is null then return app_private.rpc_result('stale_state'); end if;
      decision := app_private.touch_spectator(target,true,conn,actor.auth_user_id,generation,at_time,disconnect,false);
    end if;
    return app_private.rpc_result(decision);
  end if;

  if code is not null then
    select * into chosen_room from app_private.rooms r where r.code=spectator_command.code and r.closed_at is null;
  end if;
  if kind='join_spectator' then
    select * into game from app_private.matches where id=coalesce(chosen_room.current_match_id,target);
  end if;

  -- Expiry can advance the generation while the caller waits for the guard.
  if expected_participation is distinct from
    (select participation_generation from app_private.accounts where id=actor.account_id)
    then return app_private.rpc_result('stale_state'); end if;
  if kind='join_spectator' and current_slot.id is not null then
    if current_slot.role<>'spectator' or not coalesce(current_slot.room_id=chosen_room.id or current_slot.match_id=game.id,false)
      then return app_private.rpc_result('stale_state'); end if;
    scope_id := current_slot.id;
  else
    decision := app_private.take_rate_limit('admission',actor.auth_user_id,actor.account_id,at_time);
    if decision<>'ok' then return app_private.rpc_result(decision); end if;
    if kind='leave_spectator' then
      if current_slot.role is distinct from 'spectator' or current_slot.id is distinct from target then
        return app_private.rpc_result('stale_state');
      end if;
      perform app_private.release_participations(array[actor.account_id]);
    else
      if code is not null and chosen_room.id is null then return app_private.rpc_result('not_found'); end if;
      if code is null and (game.id is null or game.mode<>'random') then return app_private.rpc_result('not_found'); end if;
      if game.id is not null and (not app_private.can_watch_live(game,at_time)
        or (code is null and game.state<>'playing')) then return app_private.rpc_result('stale_state'); end if;
      decision := app_private.admission_capacity('spectator',chosen_room.id,game.id);
      if decision<>'ok' then return app_private.rpc_result(decision); end if;
      scope_id := app_private.acquire_participation(actor.account_id,'spectator',
        case when game.id is null then chosen_room.id end,null,game.id,at_time);
    end if;
  end if;

  if kind='join_spectator' then
    decision := app_private.touch_spectator(scope_id,false,conn,actor.auth_user_id,generation,at_time,false,true);
    if decision<>'ok' then return app_private.rpc_result(decision); end if;
  end if;

  insert into app_private.command_receipts(account_id,operation_id,auth_user_id,binding_generation,
    operation_kind,target_id,match_id,result_id,accepted_at,admission_generation,connection_id,spectator_room_code)
  values (actor.account_id,operation,actor.auth_user_id,generation,kind,coalesce(chosen_room.id,target),
    game.id,scope_id,at_time,expected_participation,conn,code);
  return app_private.rpc_result('ok') || app_private.participation_view(actor.account_id,at_time);
end
$$;

create function app_private.spectator_rpc(kind text, payload jsonb) returns jsonb
language plpgsql volatile set search_path=''
as $$
declare
  generation integer := app_private.rpc_generation(payload->'bindingGeneration');
  expected_participation integer := app_private.rpc_generation(payload->'participationGeneration');
  operation uuid := app_private.rpc_uuid(payload->>'operationId');
  target uuid := app_private.rpc_uuid(payload->>case kind when 'join_spectator' then 'matchId' else 'participationId' end);
  code text := app_private.normalized_room_code(payload->>'code');
  conn uuid := app_private.rpc_uuid(payload->>'connectionId');
  disconnect boolean := coalesce(payload->'disconnected'='true'::jsonb,false);
  allowed text[];
begin
  perform app_private.no_store();
  allowed := case kind
    when 'join_spectator' then array['bindingGeneration','participationGeneration','operationId','matchId','code','connectionId']
    when 'leave_spectator' then array['bindingGeneration','participationGeneration','operationId','participationId']
    else array['bindingGeneration','participationId','connectionId','disconnected'] end;
  if not app_private.rpc_payload(payload,512,allowed) or generation is null
    or (kind<>'spectator_heartbeat' and (expected_participation is null or operation is null))
    or (kind<>'leave_spectator' and conn is null)
    or (kind='join_spectator' and (num_nonnulls(target,code)<>1 or (payload?'code' and payload?'matchId')))
    or (payload?'code' and jsonb_typeof(payload->'code')<>'string')
    or (kind<>'join_spectator' and target is null)
    or (payload?'disconnected' and jsonb_typeof(payload->'disconnected')<>'boolean') then
    return app_private.rpc_result('invalid_input');
  end if;
  return app_private.spectator_command(kind,generation,expected_participation,operation,target,code,conn,disconnect);
exception when others then return app_private.rpc_result('internal_error');
end
$$;

create function api.join_spectator(payload jsonb) returns jsonb
language sql volatile security definer set search_path=''
as $$ select app_private.spectator_rpc('join_spectator',payload) $$;

create function api.leave_spectator(payload jsonb) returns jsonb
language sql volatile security definer set search_path=''
as $$ select app_private.spectator_rpc('leave_spectator',payload) $$;

create function api.spectator_heartbeat(payload jsonb) returns jsonb
language sql volatile security definer set search_path=''
as $$ select app_private.spectator_rpc('spectator_heartbeat',payload) $$;

-- Use the same clock and lease predicate as admission, including when Cron
-- has not yet removed an expired slot.
create function app_private.live_match_role(actor_id uuid,target uuid,at_time timestamptz)
returns app_private.participation_role
language sql stable set search_path=''
as $$
  select app_private.active_match_role(actor_id,target)
  from app_private.active_participations p
  where p.account_id=actor_id and p.match_id=target and (p.role='player' or
    coalesce(app_private.spectator_until(p.id,p.absent_since),'infinity'::timestamptz)>at_time)
$$;

create function app_private.read_match(kind text,generation integer,target uuid,after_turn integer,through_turn integer)
returns jsonb
language plpgsql volatile set search_path=''
as $$
declare
  actor record;
  at_time timestamptz;
  game app_private.matches;
  viewer app_private.participation_role;
  state jsonb;
  history jsonb;
  last_turn integer;
  cursor_turn integer;
begin
  select * into actor from app_private.current_actor(generation,false);
  if actor.reason<>'ok' then return app_private.rpc_result(actor.reason); end if;
  at_time := app_private.lock_admission();
  select * into actor from app_private.lock_actor(generation,false);
  if actor.reason<>'ok' then return app_private.rpc_result(actor.reason); end if;
  perform app_private.prepare_participant(actor.account_id,at_time);

  select * into game from app_private.matches where id=target;
  if game.id is null then
    if kind='get_match' then
      state := app_private.participation_view(actor.account_id,at_time)->'participation';
      if state->>'waitId'=target::text and state->>'state' in ('waiting_room','waiting_random') then
        return app_private.rpc_result('ok') || jsonb_build_object('participation',state,'serverTime',at_time);
      end if;
    end if;
    return app_private.rpc_result('not_found');
  end if;

  if game.ended_at is null then
    viewer := app_private.live_match_role(actor.account_id,target,at_time);
    if viewer is null then return app_private.rpc_result('forbidden'); end if;
    perform app_private.observe_match(target,at_time);
    select * into game from app_private.matches where id=target;
  end if;

  if game.ended_at is not null then
    viewer := app_private.result_match_role(actor.account_id,target,at_time);
    if viewer is null then return app_private.rpc_result('forbidden'); end if;
    if kind='get_result' then
      return app_private.rpc_result('ok') || app_private.match_result_view(actor.account_id,target,at_time,false)
        || app_private.rematch_view(actor.account_id,target,at_time);
    elsif kind='get_match' then
      return app_private.rpc_result('ok') || jsonb_build_object('matchId',target,'state',game.state,
        'resultId',target,'serverTime',at_time) ||
        case when game.state='finished' then jsonb_build_object('version',game.state_version) else '{}'::jsonb end;
    elsif game.state<>'finished' then
      return app_private.rpc_result('forbidden');
    end if;
  elsif kind='get_result' then
    return app_private.rpc_result('stale_state');
  elsif kind='get_match' then
    return app_private.rpc_result('ok') || jsonb_build_object('participation',
      app_private.participation_view(actor.account_id,at_time)->'participation','serverTime',at_time);
  end if;

  select coalesce(max(turn_no),0) into last_turn from app_private.guesses where match_id=target;
  if through_turn is not null and through_turn>last_turn then return app_private.rpc_result('stale_state'); end if;
  last_turn := coalesce(through_turn,last_turn);
  select coalesce(jsonb_agg(app_private.guess_projection(g) order by g.turn_no),'[]'::jsonb),max(g.turn_no)
  into history,cursor_turn from (
    select * from app_private.guesses where match_id=target and turn_no>after_turn and turn_no<=last_turn
    order by turn_no limit 100
  ) g;
  return app_private.rpc_result('ok') || jsonb_strip_nulls(jsonb_build_object(
    'matchId',target,'version',game.state_version,'historyTail',last_turn,'rows',history,
    'nextAfterTurn',case when cursor_turn<last_turn then cursor_turn end));
end
$$;

create function app_private.rpc_nonnegative_integer(input jsonb) returns integer
language sql immutable set search_path=''
as $$
  select case when input='0'::jsonb then 0 else app_private.rpc_generation(input) end
$$;

create function app_private.match_read_rpc(kind text,payload jsonb) returns jsonb
language plpgsql volatile set search_path=''
as $$
declare
  generation integer := app_private.rpc_generation(payload->'bindingGeneration');
  target uuid := app_private.rpc_uuid(payload->>'matchId');
  after_turn integer := app_private.rpc_nonnegative_integer(payload->'afterTurn');
  through_turn integer := app_private.rpc_nonnegative_integer(payload->'throughTurn');
  allowed text[] := array['bindingGeneration','matchId'];
begin
  perform app_private.no_store();
  if kind='get_history' then allowed := allowed || array['afterTurn','throughTurn']; end if;
  if not app_private.rpc_payload(payload,256,allowed) or generation is null or target is null
    or (payload?'afterTurn' and after_turn is null) or (payload?'throughTurn' and through_turn is null)
    or after_turn>through_turn then return app_private.rpc_result('invalid_input'); end if;
  return app_private.read_match(kind,generation,target,coalesce(after_turn,0),through_turn);
exception when others then return app_private.rpc_result('internal_error');
end
$$;

create function api.get_match(payload jsonb) returns jsonb
language sql volatile security definer set search_path=''
as $$ select app_private.match_read_rpc('get_match',payload) $$;

create function api.get_history(payload jsonb) returns jsonb
language sql volatile security definer set search_path=''
as $$ select app_private.match_read_rpc('get_history',payload) $$;

create function api.get_result(payload jsonb) returns jsonb
language sql volatile security definer set search_path=''
as $$ select app_private.match_read_rpc('get_result',payload) $$;

grant execute on function app_private.public_match_players(uuid),app_private.can_watch_live(app_private.matches,timestamptz),
  app_private.prepare_participant(uuid,timestamptz),app_private.observe_match(uuid,timestamptz),
  app_private.spectator_command(text,integer,integer,uuid,uuid,text,uuid,boolean,timestamptz),
  app_private.spectator_rpc(text,jsonb),app_private.live_match_role(uuid,uuid,timestamptz),
  app_private.rpc_nonnegative_integer(jsonb),app_private.read_match(text,integer,uuid,integer,integer),
  app_private.match_read_rpc(text,jsonb) to app_rpc;

grant execute on function api.public_live_matches(jsonb) to anon,authenticated;
grant execute on function api.join_spectator(jsonb),api.leave_spectator(jsonb),api.spectator_heartbeat(jsonb),
  api.get_match(jsonb),api.get_history(jsonb),api.get_result(jsonb) to authenticated;
grant create on schema api to app_rpc;
alter function api.public_live_matches(jsonb) owner to app_rpc;
alter function api.join_spectator(jsonb) owner to app_rpc;
alter function api.leave_spectator(jsonb) owner to app_rpc;
alter function api.spectator_heartbeat(jsonb) owner to app_rpc;
alter function api.get_match(jsonb) owner to app_rpc;
alter function api.get_history(jsonb) owner to app_rpc;
alter function api.get_result(jsonb) owner to app_rpc;
revoke create on schema api from app_rpc;

create or replace function app_private.participation_view(actor_id uuid, observed_at timestamptz) returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_strip_nulls(jsonb_build_object('participationGeneration',a.participation_generation,'serverTime',observed_at,
    'lastResult',case when app_private.result_match_role(a.id,ended.id,observed_at) is not null
      then jsonb_build_object('matchId',ended.id,'state',ended.state) end,
    'participation', coalesce(
      case
        when p.room_id is not null and r.closed_at is null and app_private.before_deadline(observed_at,r.wait_expires_at)
          and (p.role='player' or coalesce(app_private.spectator_until(p.id,p.absent_since),'infinity'::timestamptz)>observed_at) then
          jsonb_build_object('id', p.id, 'state','waiting_room','mode','room','role',p.role,
            'waitId',r.id,'code',r.code,'deadlineAt',r.wait_expires_at,'version',r.state_version,
            'players',(select jsonb_build_array(jsonb_build_object('nameEn',host.public_user_id,
              'nameJa', coalesce(host.name_ja,host.public_user_id))) from app_private.accounts host where host.id=r.host_account_id),
            'spectators',(select count(*) from app_private.active_participations room_viewer
              where room_viewer.room_id=r.id and room_viewer.role='spectator'
                and coalesce(app_private.spectator_until(room_viewer.id,room_viewer.absent_since),'infinity'::timestamptz)>observed_at))
        when p.random_wait_id is not null and app_private.before_deadline(observed_at,w.expires_at) then
          jsonb_build_object('id',p.id,'state','waiting_random','mode','random','role',p.role,
            'waitId',w.id,'deadlineAt',w.expires_at)
        when m.id is not null and app_private.live_match_role(a.id,m.id,observed_at) is not null then
          jsonb_strip_nulls(jsonb_build_object('id',p.id,'state',m.state,'mode',m.mode,'role',p.role,
            'matchId',m.id,'code',match_room.code,'deadlineAt',m.deadline_at,'version',m.state_version,
            'historyTail',coalesce((select max(turn_no) from app_private.guesses where match_id=m.id),0),
            'phaseStartedAt',m.phase_started_at,'turnNo',m.turn_no,'turnSlot',m.turn_slot,'finalTurn',m.final_turn,
            'status',case when observed_at>=m.deadline_at or incident.kind is not null
              then 'checking' end,
            'mySecret',case when p.role='player' then (
              select s.digits from app_private.match_secrets s
              join app_private.match_players mp on (mp.match_id,mp.slot)=(s.match_id,s.player_slot)
              where mp.match_id=m.id and mp.account_id=a.id) end,
            'players',(select jsonb_agg(jsonb_build_object('nameEn',mp.name_en,'nameJa',mp.name_ja,
              'rating',mp.rating,'slot',mp.slot,'ready',s.player_slot is not null,
              'attempts',coalesce((select max(attempt_no) from app_private.guesses
                where match_id=mp.match_id and player_slot=mp.slot),0)) order by mp.slot)
              from app_private.match_players mp left join app_private.match_secrets s
                on (mp.match_id,mp.slot)=(s.match_id,s.player_slot) where mp.match_id=m.id),
            'spectators',(select count(*) from app_private.active_participations where match_id = m.id and role = 'spectator'
              and coalesce(app_private.spectator_until(id,absent_since),'infinity'::timestamptz)>observed_at)))
      end,
      case when n.expires_at > observed_at then jsonb_build_object('state','wait_ended','mode',n.mode,
        'waitId',n.wait_id,'endReason',n.reason,'endedAt',n.ended_at) end,
      jsonb_build_object('state','none'))))
  from app_private.accounts a
  left join app_private.active_participations p on p.account_id = a.id
  left join app_private.rooms r on r.id = p.room_id
  left join app_private.random_waits w on w.id = p.random_wait_id
  left join app_private.matches m on m.id = p.match_id
  left join app_private.rooms match_room on match_room.id = m.room_id
  left join app_private.wait_notices n on n.account_id = a.id
  left join app_private.matches ended on ended.id=a.last_ended_match_id
  left join app_private.match_incidents incident on (incident.match_id,incident.turn_no)=(m.id,m.turn_no)
    and incident.confirmed_through is null
  where a.id = actor_id
$$;


create function app_private.match_result_view(actor_id uuid, target uuid, observed_at timestamptz,include_history boolean) returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_build_object('matchId',m.id,'state',m.state,'endReason',m.end_reason)
    || case when m.state='finished' then jsonb_build_object(
      'mode',m.mode,'endedAt',m.ended_at,'winnerSlot',m.winner_slot,
      'historyTail',coalesce((select max(turn_no) from app_private.guesses where match_id=m.id),0),
      'players',(select jsonb_agg(jsonb_build_object('slot',p.slot,'nameEn',p.name_en,'nameJa',p.name_ja,
        'rating',p.rating,'digits',s.digits,'attempts',coalesce(g.attempts,0),'solved',coalesce(g.solved,false))
        order by p.slot) from app_private.match_players p
        join app_private.match_secrets s on (s.match_id,s.player_slot)=(p.match_id,p.slot)
        left join lateral (select max(attempt_no) attempts, bool_or(hits=3) solved
          from app_private.guesses where match_id=p.match_id and player_slot=p.slot) g on true
        where p.match_id=m.id))
      || case when include_history then jsonb_build_object('history',coalesce((select jsonb_agg(app_private.guess_projection(g) order by g.turn_no)
        from app_private.guesses g where g.match_id=m.id),'[]'::jsonb)) else '{}'::jsonb end
      || case when access.role='player' then jsonb_build_object('settlement',
        (select ms.result_by_slot->p.slot::text from app_private.match_settlements ms
         join app_private.match_players p on p.match_id=ms.match_id where ms.match_id=m.id and p.account_id=actor_id))
        else '{}'::jsonb end
    when access.role='player' then jsonb_build_object('mode',m.mode,'endedAt',m.ended_at)
    else '{}'::jsonb end
  from app_private.matches m
  cross join lateral (select app_private.result_match_role(actor_id,target,observed_at) as role) access
  where m.id=target and access.role is not null
$$;

create or replace function app_private.match_result_view(actor_id uuid,target uuid,observed_at timestamptz) returns jsonb
language sql stable set search_path=''
return app_private.match_result_view(actor_id,target,observed_at,true);

grant execute on function app_private.match_result_view(uuid,uuid,timestamptz,boolean) to app_rpc;
