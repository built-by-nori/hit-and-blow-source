create type app_private.match_command as enum ('set_secret', 'cancel_setup', 'submit_guess', 'forfeit');
create type app_private.incident_kind as enum ('api_gap', 'api_failure', 'cron_gap', 'management', 'inconsistent');

create table app_private.match_secrets (
  match_id uuid not null,
  player_slot smallint not null,
  digits text not null check (app_private.rpc_digits(to_jsonb(digits))),
  primary key (match_id, player_slot),
  foreign key (match_id, player_slot) references app_private.match_players on delete cascade
);

create table app_private.guesses (
  match_id uuid not null,
  turn_no integer not null check (turn_no > 0),
  player_slot smallint not null,
  attempt_no integer not null check (attempt_no > 0),
  digits text not null check (app_private.rpc_digits(to_jsonb(digits))),
  hits integer not null check (hits between 0 and 3),
  blows integer not null check (blows between 0 and 3 and hits + blows <= 3),
  accepted_at timestamptz not null,
  primary key (match_id, turn_no),
  unique (match_id, player_slot, attempt_no),
  foreign key (match_id, player_slot) references app_private.match_players on delete cascade
);

create table app_private.match_incidents (
  match_id uuid not null references app_private.matches on delete cascade,
  turn_no integer not null,
  phase_started_at timestamptz not null,
  incident_id uuid not null default gen_random_uuid(),
  kind app_private.incident_kind not null,
  gap_from timestamptz not null,
  detected_at timestamptz not null check (detected_at >= gap_from),
  confirmed_through timestamptz check (confirmed_through >= detected_at),
  primary key (match_id, turn_no)
);

alter table app_private.command_receipts
  add column guess_turn_no integer check (guess_turn_no > 0);

alter table app_private.match_secrets enable row level security;
alter table app_private.guesses enable row level security;
alter table app_private.match_incidents enable row level security;
create policy app_rpc_access on app_private.match_secrets to app_rpc using (true) with check (true);
create policy app_rpc_access on app_private.guesses to app_rpc using (true) with check (true);
create policy app_rpc_access on app_private.match_incidents to app_rpc using (true) with check (true);
grant select, insert on app_private.match_secrets, app_private.guesses to app_rpc;
grant select, insert, update on app_private.match_incidents to app_rpc;

create function app_private.judge_guess(answer text, attempt text)
returns table(hits integer, blows integer)
language sql immutable strict set search_path = ''
as $$
  select hits::integer, (overlap - hits)::integer
  from (
    select count(*) filter (where digit = substr(answer,i,1)) as hits,
      count(*) filter (where strpos(answer,digit) > 0) as overlap
    from generate_series(1,3) i cross join lateral (select substr(attempt,i,1) as digit) d
  ) tally
$$;

create function app_private.guess_projection(g app_private.guesses) returns jsonb
language sql immutable strict set search_path = ''
return jsonb_build_object('turnNo',g.turn_no,'slot',g.player_slot,'attemptNo',g.attempt_no,
  'digits',g.digits,'hits',g.hits,'blows',g.blows);

create function app_private.match_result_view(actor_id uuid, target uuid, observed_at timestamptz) returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_build_object('matchId',m.id,'state',m.state,'endReason',m.end_reason)
    || case when m.state='finished' then jsonb_build_object(
      'mode',m.mode,'endedAt',m.ended_at,'winnerSlot',m.winner_slot,
      'players',(select jsonb_agg(jsonb_build_object('slot',p.slot,'nameEn',p.name_en,'nameJa',p.name_ja,
        'rating',p.rating,'digits',s.digits,'attempts',coalesce(g.attempts,0),'solved',coalesce(g.solved,false))
        order by p.slot) from app_private.match_players p
        join app_private.match_secrets s on (s.match_id,s.player_slot)=(p.match_id,p.slot)
        left join lateral (select max(attempt_no) attempts, bool_or(hits=3) solved
          from app_private.guesses where match_id=p.match_id and player_slot=p.slot) g on true
        where p.match_id=m.id),
      'history',coalesce((select jsonb_agg(app_private.guess_projection(g) order by g.turn_no)
        from app_private.guesses g where g.match_id=m.id),'[]'::jsonb))
      || case when access.role='player' then jsonb_build_object('settlement',
        (select ms.result_by_slot->p.slot::text from app_private.match_settlements ms
         join app_private.match_players p on p.match_id=ms.match_id where ms.match_id=m.id and p.account_id=actor_id))
        else '{}'::jsonb end
    else '{}'::jsonb end
  from app_private.matches m
  cross join lateral (select app_private.result_match_role(actor_id,target,observed_at) as role) access
  where m.id=target and access.role is not null
$$;

create or replace function app_private.participation_view(actor_id uuid, observed_at timestamptz) returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_strip_nulls(jsonb_build_object('participationGeneration',a.participation_generation,'serverTime',observed_at,
    'lastResult',case when app_private.result_match_role(a.id,ended.id,observed_at) is not null
      then jsonb_build_object('matchId',ended.id,'state',ended.state) end,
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
            'phaseStartedAt',m.phase_started_at,'turnNo',m.turn_no,'turnSlot',m.turn_slot,'finalTurn',m.final_turn,
            'status',case when observed_at>=m.deadline_at or incident.kind in ('management','inconsistent')
              then 'checking' end,
            'mySecret',case when p.role='player' then (
              select s.digits from app_private.match_secrets s
              join app_private.match_players mp on (mp.match_id,mp.slot)=(s.match_id,s.player_slot)
              where mp.match_id=m.id and mp.account_id=a.id) end,
            'players',(select jsonb_agg(jsonb_build_object('nameEn',mp.name_en,'nameJa',mp.name_ja,
              'rating',mp.rating,'slot',mp.slot,'ready',s.player_slot is not null) order by mp.name_en collate "C")
              from app_private.match_players mp left join app_private.match_secrets s
                on (mp.match_id,mp.slot)=(s.match_id,s.player_slot) where mp.match_id=m.id),
            'spectators',(select count(*) from app_private.active_participations where match_id = m.id and role = 'spectator')))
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

-- Callers acquire the admission guard first; all participating accounts lock in ID order.
create function app_private.lock_match_accounts(target uuid) returns void
language sql volatile set search_path = ''
as $$
  select app_private.lock_accounts(array(
    select account_id from app_private.active_participations where match_id=target
    union select account_id from app_private.match_players where match_id=target))
$$;

create function app_private.verify_match_state(game app_private.matches) returns void
language plpgsql stable set search_path = ''
as $$
declare prior app_private.guesses;
begin
  if (select count(*) from app_private.match_players where match_id=game.id) <> 2
    or (select count(*) from app_private.active_participations p
      join app_private.match_players mp on (mp.match_id,mp.account_id)=(p.match_id,p.account_id)
      where p.match_id=game.id and p.role='player') <> 2
    or (select count(*) from app_private.active_participations p where p.match_id=game.id and p.role='player') <> 2
    or exists (select from app_private.match_settlements where match_id=game.id)
    or game.deadline_at is distinct from app_private.phase_deadline(game.state,game.phase_started_at)
  then raise exception using errcode='HB001', message='inconsistent match state'; end if;

  select * into prior from app_private.guesses where match_id=game.id order by turn_no desc limit 1;
  if (game.state='setup' and (prior.turn_no is not null or game.final_turn or
    (select count(*) from app_private.match_secrets where match_id=game.id)=2))
    or (game.state='playing' and (
      (select count(*) from app_private.match_secrets where match_id=game.id)<>2 or
      game.turn_no is distinct from coalesce(prior.turn_no,0)+1 or
      game.turn_slot is distinct from (case when prior.turn_no is null then 1 else 3-prior.player_slot end) or
      game.final_turn is distinct from coalesce(prior.player_slot=1 and prior.hits=3,false) or
      (prior.player_slot=2 and prior.hits=3)))
  then raise exception using errcode='HB001', message='inconsistent turn state'; end if;
end;
$$;

create function app_private.record_match_incident(
  game app_private.matches, cause app_private.incident_kind, evidence_from timestamptz, observed_at timestamptz
) returns void
language sql volatile set search_path = ''
as $$
  with recorded as (
    insert into app_private.match_incidents as i (match_id,turn_no,phase_started_at,kind,gap_from,detected_at)
    values (game.id,game.turn_no,game.phase_started_at,cause,evidence_from,observed_at)
    on conflict (match_id,turn_no) do update set incident_id=excluded.incident_id, kind=excluded.kind,
      gap_from=excluded.gap_from, detected_at=excluded.detected_at, confirmed_through=null
    where i.confirmed_through is not null or (
      cause in ('management','inconsistent') and i.kind not in ('management','inconsistent'))
    returning match_id
  )
  update app_private.matches set state_version=state_version+1 where id in (select match_id from recorded)
$$;

create function app_private.finish_match(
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
  elsif terminal='void' then
    update app_private.rooms set closed_at=result_at where current_match_id=target and closed_at is null;
  end if;

  insert into app_private.result_audience(match_id, account_id, admitted_at)
  select p.match_id,p.account_id,result_at from app_private.active_participations p
  where p.match_id=target and p.role='spectator' and p.joined_at<=result_at
    and coalesce(p.absent_since+interval '30 seconds','infinity'::timestamptz)>result_at;
  select array_agg(account_id order by account_id) into release_ids
  from app_private.active_participations where match_id=target;
  update app_private.accounts set last_ended_match_id=target
  where id in (select account_id from app_private.result_audience where match_id=target
    union select account_id from app_private.match_players where match_id=target);
  perform app_private.release_participations(release_ids);
  return true;
end;
$$;

create function app_private.apply_match_command(
  game app_private.matches, player_slot smallint, command app_private.match_command,
  digits text, expected_turn integer, received_at timestamptz, synthetic_transition timestamptz
) returns api.reason_code
language plpgsql volatile set search_path = ''
as $$
declare
  transition_at timestamptz;
  answer text;
  attempt integer;
  judgement record;
begin
  if game.state is distinct from (case when command in ('set_secret','cancel_setup') then
    'setup' else 'playing' end)::app_private.match_state then return 'stale_state'; end if;

  case command
    when 'set_secret' then
      insert into app_private.match_secrets values(game.id,player_slot,digits) on conflict do nothing;
      if not found then return 'stale_state'; end if;
      if exists (select from app_private.match_secrets s where s.match_id=game.id and s.player_slot<>apply_match_command.player_slot) then
        transition_at := coalesce(synthetic_transition,clock_timestamp());
        update app_private.matches set state='playing',turn_no=1,turn_slot=1,started_at=transition_at,
          phase_started_at=transition_at,deadline_at=app_private.phase_deadline('playing',transition_at),
          state_version=state_version+1 where id=game.id;
      else
        update app_private.matches set state_version=state_version+1 where id=game.id;
      end if;
    when 'cancel_setup' then
      perform app_private.finish_match(game.id,'setup_cancelled',null,received_at,
        coalesce(synthetic_transition,clock_timestamp()));
    when 'forfeit' then
      perform app_private.finish_match(game.id,'forfeit',(3-player_slot)::smallint,received_at,
        coalesce(synthetic_transition,clock_timestamp()));
    when 'submit_guess' then
      if (expected_turn,player_slot) is distinct from (game.turn_no,game.turn_slot) then return 'stale_state'; end if;
      select s.digits into strict answer from app_private.match_secrets s
        where s.match_id=game.id and s.player_slot<>apply_match_command.player_slot;
      select coalesce(max(g.attempt_no),0)+1 into attempt from app_private.guesses g
        where g.match_id=game.id and g.player_slot=apply_match_command.player_slot;
      select * into judgement from app_private.judge_guess(answer,digits);
      insert into app_private.guesses values(game.id,game.turn_no,player_slot,attempt,
        digits,judgement.hits,judgement.blows,received_at);
      transition_at := coalesce(synthetic_transition,clock_timestamp());
      if game.final_turn or (player_slot=2 and judgement.hits=3) then
        if game.final_turn and judgement.hits=3 then
          perform app_private.finish_match(game.id,'draw',null,received_at,transition_at);
        else
          perform app_private.finish_match(game.id,'solved',(case when game.final_turn then 1 else 2 end)::smallint,
            received_at,transition_at);
        end if;
      else
        update app_private.matches set turn_no=game.turn_no+1,turn_slot=3-player_slot,
          final_turn=judgement.hits=3, phase_started_at=transition_at,
          deadline_at=app_private.phase_deadline('playing',transition_at),state_version=state_version+1
        where id=game.id;
      end if;
  end case;
  return 'ok';
end;
$$;

create function app_private.match_command_response(
  game app_private.matches, receipt app_private.command_receipts, observed_at timestamptz
) returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_strip_nulls(jsonb_build_object('reason','ok','matchId',game.id,
    'version',receipt.result_version,'currentVersion',game.state_version,'state',game.state,
    'acceptedAt',receipt.accepted_at,'serverTime',observed_at,
    'deadlineAt',case when game.ended_at is null then game.deadline_at end,
    'resultId',case when game.ended_at is not null then game.id end,
    'guess',case when game.state in ('playing','finished') then (
      select app_private.guess_projection(g) from app_private.guesses g
      where g.match_id=game.id and g.turn_no=receipt.guess_turn_no) end))
$$;

create function app_private.play_match(
  command app_private.match_command, expected_generation integer, operation uuid, target uuid,
  digits text, expected_turn integer, synthetic_receipt timestamptz default null,
  synthetic_transition timestamptz default null
) returns jsonb
language plpgsql volatile set search_path = ''
as $$
declare
  actor record;
  received_at timestamptz;
  game app_private.matches;
  actor_slot smallint;
  receipt app_private.command_receipts;
  decision api.reason_code;
begin
  select * into actor from app_private.current_actor(expected_generation,true);
  if actor.reason<>'ok' then return app_private.rpc_result(actor.reason); end if;
  received_at := app_private.lock_admission();
  received_at := coalesce(synthetic_receipt,received_at);
  perform app_private.lock_bindings(array[actor.auth_user_id]);
  select * into actor from app_private.current_actor(expected_generation,true);
  if actor.reason<>'ok' then return app_private.rpc_result(actor.reason); end if;
  select slot into actor_slot from app_private.match_players where match_id=target and account_id=actor.account_id;
  if actor_slot is null then return app_private.rpc_result('forbidden'); end if;
  perform app_private.lock_match_accounts(target);
  select * into game from app_private.matches where id=target for update;

  select * into receipt from app_private.command_receipts
  where account_id=actor.account_id and operation_id=operation;
  if found then
    select reason into decision from app_private.find_command_receipt(actor.account_id,actor.auth_user_id,
      expected_generation,operation,command::text,target);
    if decision<>'ok' or receipt.guess_turn_no is distinct from expected_turn then
      return app_private.rpc_result('operation_conflict');
    end if;
    if (game.ended_at is not null and app_private.result_match_role(actor.account_id,target,received_at) is null)
      or (game.ended_at is null and app_private.active_match_role(actor.account_id,target) is null)
    then return app_private.rpc_result('stale_state'); end if;
    if (command='set_secret' and digits is distinct from
      (select s.digits from app_private.match_secrets s where s.match_id=target and s.player_slot=actor_slot))
      or (command='submit_guess' and digits is distinct from
      (select g.digits from app_private.guesses g where g.match_id=target and g.turn_no=expected_turn and g.player_slot=actor_slot))
    then return app_private.rpc_result('operation_conflict'); end if;
    return app_private.match_command_response(game,receipt,coalesce(synthetic_transition,synthetic_receipt,clock_timestamp()));
  end if;
  if game.ended_at is not null then return app_private.rpc_result('stale_state'); end if;

  decision := app_private.take_rate_limit('match_command',actor.auth_user_id,actor.account_id,received_at);
  if decision<>'ok' then return app_private.rpc_result(decision); end if;
  begin
    perform app_private.collect_probe_results(received_at);
    decision := app_private.inspect_match_deadline(game,received_at,synthetic_transition);
    if decision='unavailable' then
      return app_private.rpc_result(decision)||jsonb_build_object('status','checking');
    elsif decision<>'ok' then
      return app_private.rpc_result(decision);
    end if;
    decision := app_private.apply_match_command(game,actor_slot,command,digits,expected_turn,received_at,synthetic_transition);
    if decision<>'ok' then return app_private.rpc_result(decision); end if;
    select * into game from app_private.matches where id=target;
    insert into app_private.command_receipts(account_id,operation_id,auth_user_id,binding_generation,
      operation_kind,target_id,match_id,result_version,accepted_at,guess_turn_no)
    values(actor.account_id,operation,actor.auth_user_id,expected_generation,command::text,target,target,
      game.state_version,received_at,expected_turn) returning * into receipt;
  exception when sqlstate 'HB001' then
    perform app_private.record_match_incident(game,'inconsistent',game.phase_started_at,received_at);
    return app_private.rpc_result('unavailable')||jsonb_build_object('status','checking');
  end;
  return app_private.match_command_response(game,receipt,coalesce(synthetic_transition,synthetic_receipt,clock_timestamp()));
end;
$$;

create function app_private.match_rpc(command app_private.match_command, payload jsonb) returns jsonb
language plpgsql volatile set search_path = ''
as $$
declare
  generation integer := app_private.rpc_generation(payload->'bindingGeneration');
  target uuid := app_private.rpc_uuid(payload->>'matchId');
  operation uuid := app_private.rpc_uuid(payload->>'operationId');
  turn integer;
  expected_phase text := case when command in ('set_secret','cancel_setup') then 'setup' else 'playing' end;
  keys text[] := array['bindingGeneration','matchId','operationId','phase'];
begin
  perform app_private.no_store();
  if command in ('set_secret','submit_guess') then
    keys := keys || 'digits'::text;
    if not app_private.rpc_digits(payload->'digits') then return app_private.rpc_result('invalid_input'); end if;
  else
    keys := keys || 'confirmed'::text;
    if payload->'confirmed' is distinct from 'true'::jsonb then return app_private.rpc_result('invalid_input'); end if;
  end if;
  if command='submit_guess' then
    keys := keys || 'turnNo'::text;
    turn := app_private.rpc_generation(payload->'turnNo');
    if turn is null then return app_private.rpc_result('invalid_input'); end if;
  end if;
  if not app_private.rpc_payload(payload,512,keys) or generation is null or target is null or operation is null
    or payload->'phase' is distinct from to_jsonb(expected_phase)
  then return app_private.rpc_result('invalid_input'); end if;

  return app_private.play_match(command,generation,operation,target,payload->>'digits',turn);
exception when others then
  return app_private.rpc_result('internal_error');
end;
$$;

create function api.set_secret(payload jsonb) returns jsonb
language sql volatile security definer set search_path = ''
return app_private.match_rpc('set_secret',payload);

create function api.cancel_setup(payload jsonb) returns jsonb
language sql volatile security definer set search_path = ''
return app_private.match_rpc('cancel_setup',payload);

create function api.submit_guess(payload jsonb) returns jsonb
language sql volatile security definer set search_path = ''
return app_private.match_rpc('submit_guess',payload);

create function api.forfeit(payload jsonb) returns jsonb
language sql volatile security definer set search_path = ''
return app_private.match_rpc('forfeit',payload);

grant execute on function app_private.judge_guess(text,text), app_private.guess_projection(app_private.guesses),
  app_private.match_result_view(uuid,uuid,timestamptz), app_private.lock_match_accounts(uuid),
  app_private.verify_match_state(app_private.matches),
  app_private.record_match_incident(app_private.matches,app_private.incident_kind,timestamptz,timestamptz),
  app_private.finish_match(uuid,app_private.match_end_reason,smallint,timestamptz,timestamptz),
  app_private.apply_match_command(app_private.matches,smallint,app_private.match_command,text,integer,timestamptz,timestamptz),
  app_private.match_command_response(app_private.matches,app_private.command_receipts,timestamptz),
  app_private.play_match(app_private.match_command,integer,uuid,uuid,text,integer,timestamptz,timestamptz),
  app_private.match_rpc(app_private.match_command,jsonb) to app_rpc;
grant execute on function api.set_secret(jsonb), api.cancel_setup(jsonb), api.submit_guess(jsonb), api.forfeit(jsonb) to authenticated;
grant create on schema api to app_rpc;
alter function api.set_secret(jsonb) owner to app_rpc;
alter function api.cancel_setup(jsonb) owner to app_rpc;
alter function api.submit_guess(jsonb) owner to app_rpc;
alter function api.forfeit(jsonb) owner to app_rpc;
revoke create on schema api from app_rpc;
