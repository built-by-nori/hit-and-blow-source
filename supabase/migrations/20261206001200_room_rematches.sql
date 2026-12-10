alter table app_private.command_receipts add column requested_flag boolean;

create function app_private.rematch_view(actor_id uuid,target uuid,at_time timestamptz) returns jsonb
language sql stable set search_path=''
as $$
  select coalesce((
    select jsonb_build_object('rematch',jsonb_strip_nulls(jsonb_build_object(
      'status',case when o.status='open' and at_time>=o.deadline_at then 'expired' else o.status end,
      'deadlineAt',o.deadline_at,'firstWants',o.first_wants,'secondWants',o.second_wants,
      'mySlot',p.slot,'watchId',case when o.status='open' then w.id end,
      'watchWants',case when o.status='open' then w.wants end,'watchStatus',w.outcome,
      'nextMatchId',case when active.match_id=o.next_match_id then active.match_id end)))
    from app_private.rematch_offers o
    left join app_private.match_players p on p.match_id=o.match_id and p.account_id=actor_id
    left join app_private.rematch_watch w on w.match_id=o.match_id and w.account_id=actor_id
      and (w.outcome is not null or (o.status='open' and at_time<o.deadline_at
        and app_private.spectator_until(w.id,w.joined_at)>at_time))
    left join app_private.active_participations active on active.account_id=actor_id
    where o.match_id=target and app_private.result_match_role(actor_id,target,at_time) is not null
  ),'{}'::jsonb)
$$;

create or replace function app_private.before_participation_insert() returns trigger
language plpgsql set search_path=''
as $$
begin
  update app_private.rematch_offers o set status='closed'
  where o.status='open' and exists (
    select from app_private.match_players p where p.match_id=o.match_id and p.account_id=new.account_id
  );
  delete from app_private.rematch_watch w using app_private.rematch_offers o
  where w.match_id=o.match_id and w.account_id=new.account_id
    and (new.match_id is null or new.match_id is distinct from o.next_match_id);
  return new;
end
$$;

create function app_private.close_rematch_room() returns trigger
language plpgsql set search_path=''
as $$
begin
  update app_private.rooms set closed_at=least(new.deadline_at,clock_timestamp())
    where current_match_id=new.match_id and closed_at is null;
  delete from app_private.rematch_watch where match_id=new.match_id;
  return null;
end
$$;
create trigger close_rematch_room after update of status on app_private.rematch_offers
for each row when (old.status='open' and new.status not in ('open','started'))
execute function app_private.close_rematch_room();

create function app_private.start_rematch(target uuid,at_time timestamptz,transition_at timestamptz default null)
returns void
language plpgsql volatile set search_path=''
as $$
declare
  players uuid[];
  target_room uuid;
  available integer;
  next_match uuid;
  watch app_private.rematch_watch;
  new_scope uuid;
begin
  select array_agg(account_id order by slot) into players from app_private.match_players where match_id=target;
  select id into target_room from app_private.rooms where current_match_id=target and closed_at is null;
  if target_room is null or cardinality(players) is distinct from 2
    or exists (select from app_private.active_participations where account_id=any(players)) then
    update app_private.rematch_offers set status='closed' where match_id=target;
    return;
  end if;
  select max_participants-(select count(*) from app_private.active_participations)
  into available from app_private.admission_settings where singleton;
  if available<2 then
    update app_private.rematch_offers set status=case when available=0 and
      (select max_participants from app_private.admission_settings where singleton)=0
      then 'unavailable' else 'full' end where match_id=target;
    return;
  end if;

  update app_private.rematch_offers set status='started' where match_id=target;
  perform app_private.acquire_participation(players[1],'player',target_room,null,null,at_time);
  perform app_private.acquire_participation(players[2],'player',target_room,null,null,at_time);
  next_match := app_private.start_setup('room',target_room,players[1],players[2],transition_at);
  update app_private.rematch_offers set next_match_id=next_match where match_id=target;

  for watch in
    select w.* from app_private.rematch_watch w where w.match_id=target and w.wants
      and app_private.spectator_until(w.id,w.joined_at)>at_time
      and not exists (select from app_private.active_participations p where p.account_id=w.account_id)
    order by w.joined_at,w.id limit least(available-2,5)
  loop
    new_scope := app_private.acquire_participation(watch.account_id,'spectator',null,null,next_match,at_time);
    update app_private.spectator_connections set participation_id=new_scope,continuation_id=null
      where continuation_id=watch.id;
    update app_private.rematch_watch set outcome='continued' where id=watch.id;
  end loop;
  update app_private.rematch_watch w set outcome='full'
    where w.match_id=target and w.outcome is null and w.wants
      and app_private.spectator_until(w.id,w.joined_at)>at_time;
  delete from app_private.spectator_connections c using app_private.rematch_watch w
    where w.match_id=target and c.continuation_id=w.id;
  delete from app_private.rematch_watch where match_id=target and outcome is null;
end
$$;

create function app_private.rematch_command(
  kind text,generation integer,operation uuid,target uuid,wants boolean,conn uuid,synthetic_time timestamptz default null
) returns jsonb
language plpgsql volatile set search_path=''
as $$
declare
  actor record;
  at_time timestamptz;
  previous app_private.command_receipts;
  offer app_private.rematch_offers;
  watch app_private.rematch_watch;
  viewer app_private.participation_role;
  player_slot smallint;
  decision api.reason_code;
begin
  select * into actor from app_private.current_actor(generation,false);
  if actor.reason<>'ok' then return app_private.rpc_result(actor.reason); end if;
  at_time := app_private.lock_admission();
  at_time := coalesce(synthetic_time,at_time);
  select * into actor from app_private.lock_actor(generation,false);
  if actor.reason<>'ok' then return app_private.rpc_result(actor.reason); end if;
  perform app_private.lock_accounts(array(
    select account_id from app_private.active_participations
    union select actor.account_id
    union select account_id from app_private.match_players where match_id=target
    union select account_id from app_private.rematch_watch where match_id=target
  ));
  perform app_private.expire_waits(at_time);
  perform app_private.expire_spectators(at_time);

  viewer := app_private.result_match_role(actor.account_id,target,at_time);
  if viewer is null or (viewer='spectator' and kind<>'set_watch_continuation')
    or (viewer='player' and kind='set_watch_continuation') then
    return app_private.rpc_result('forbidden');
  end if;
  select * into previous from app_private.command_receipts
    where account_id=actor.account_id and operation_id=operation;
  if found then
    if (previous.auth_user_id,previous.binding_generation,previous.operation_kind,previous.target_id,
        previous.requested_flag,previous.connection_id) is distinct from
       (actor.auth_user_id,generation,kind,target,wants,conn) then
      return app_private.rpc_result('operation_conflict');
    end if;
    return app_private.rpc_result('ok') || app_private.rematch_view(actor.account_id,target,at_time);
  end if;

  decision := app_private.take_rate_limit('admission',actor.auth_user_id,actor.account_id,at_time);
  if decision<>'ok' then return app_private.rpc_result(decision); end if;
  select * into offer from app_private.rematch_offers where match_id=target;
  if offer.status='expired' then return app_private.rpc_result('expired'); end if;
  if offer.status is distinct from 'open' or exists (
    select from app_private.active_participations where account_id=actor.account_id
  ) then return app_private.rpc_result('stale_state'); end if;

  if kind='close_rematch' then
    update app_private.rematch_offers set status='closed' where match_id=target;
  elsif kind='set_rematch_intent' then
    select slot into player_slot from app_private.match_players where match_id=target and account_id=actor.account_id;
    update app_private.rematch_offers set first_wants=case when player_slot=1 then wants else first_wants end,
      second_wants=case when player_slot=2 then wants else second_wants end where match_id=target returning * into offer;
    if offer.first_wants and offer.second_wants then
      perform app_private.start_rematch(target,at_time,synthetic_time);
    end if;
  elsif wants then
    select * into watch from app_private.rematch_watch where match_id=target and account_id=actor.account_id;
    if watch.id is null then
      -- An expired/withdrawn continuation cannot be recreated using an old result ACL.
      return app_private.rpc_result('stale_state');
    end if;
    decision := app_private.touch_spectator(watch.id,true,conn,actor.auth_user_id,generation,at_time,false,true);
    if decision<>'ok' then return app_private.rpc_result(decision); end if;
    update app_private.rematch_watch set wants=true where id=watch.id;
  else
    delete from app_private.rematch_watch where match_id=target and account_id=actor.account_id;
  end if;

  insert into app_private.command_receipts(account_id,operation_id,auth_user_id,binding_generation,
    operation_kind,target_id,match_id,accepted_at,requested_flag,connection_id)
  values(actor.account_id,operation,actor.auth_user_id,generation,kind,target,target,at_time,wants,conn);
  return app_private.rpc_result('ok') || app_private.rematch_view(actor.account_id,target,at_time);
end
$$;

create function app_private.rematch_rpc(kind text,payload jsonb) returns jsonb
language plpgsql volatile set search_path=''
as $$
declare
  generation integer := app_private.rpc_generation(payload->'bindingGeneration');
  operation uuid := app_private.rpc_uuid(payload->>'operationId');
  target uuid := app_private.rpc_uuid(payload->>'matchId');
  conn uuid := app_private.rpc_uuid(payload->>'connectionId');
  wants boolean := payload->'wants'='true'::jsonb;
  allowed text[] := array['bindingGeneration','operationId','matchId'];
begin
  perform app_private.no_store();
  if kind<>'close_rematch' then allowed := allowed || array['wants']; end if;
  if kind='set_watch_continuation' and wants then allowed := allowed || array['connectionId']; end if;
  if not app_private.rpc_payload(payload,512,allowed) or generation is null or operation is null or target is null
    or (kind<>'close_rematch' and coalesce(jsonb_typeof(payload->'wants'),'')<>'boolean')
    or (kind='set_watch_continuation' and wants and conn is null) then
    return app_private.rpc_result('invalid_input');
  end if;
  return app_private.rematch_command(kind,generation,operation,target,wants,conn);
exception when others then return app_private.rpc_result('internal_error');
end
$$;

create function api.set_rematch_intent(payload jsonb) returns jsonb
language sql volatile security definer set search_path=''
as $$ select app_private.rematch_rpc('set_rematch_intent',payload) $$;

create function api.close_rematch(payload jsonb) returns jsonb
language sql volatile security definer set search_path=''
as $$ select app_private.rematch_rpc('close_rematch',payload) $$;

create function api.set_watch_continuation(payload jsonb) returns jsonb
language sql volatile security definer set search_path=''
as $$ select app_private.rematch_rpc('set_watch_continuation',payload) $$;

grant execute on function app_private.rematch_view(uuid,uuid,timestamptz),
  app_private.start_rematch(uuid,timestamptz,timestamptz),
  app_private.rematch_command(text,integer,uuid,uuid,boolean,uuid,timestamptz),
  app_private.rematch_rpc(text,jsonb) to app_rpc;
grant execute on function api.set_rematch_intent(jsonb),api.close_rematch(jsonb),api.set_watch_continuation(jsonb) to authenticated;
grant create on schema api to app_rpc;
alter function api.set_rematch_intent(jsonb) owner to app_rpc;
alter function api.close_rematch(jsonb) owner to app_rpc;
alter function api.set_watch_continuation(jsonb) owner to app_rpc;
revoke create on schema api from app_rpc;
