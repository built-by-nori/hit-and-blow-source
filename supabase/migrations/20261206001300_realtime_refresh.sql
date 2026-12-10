alter table app_private.auth_bindings add column topic_id uuid not null default gen_random_uuid() unique;

create function app_private.subscription_topic(actor_id uuid,at_time timestamptz) returns text
language sql stable set search_path=''
as $$
  select 'binding:' || b.topic_id
  from app_private.auth_bindings b
  where b.auth_user_id=app_private.anonymous_auth_user() and b.account_id=actor_id and (
    exists (
      select from app_private.active_participations p
      left join app_private.rooms r on r.id=p.room_id
      left join app_private.random_waits q on q.id=p.random_wait_id
      left join app_private.matches m on m.id=p.match_id
      where p.account_id=actor_id
        and (m.ended_at is null and m.id is not null or r.closed_at is null and r.wait_expires_at>at_time or q.expires_at>at_time)
        and (p.role='player' or coalesce(app_private.spectator_until(p.id,p.absent_since),'infinity'::timestamptz)>at_time)
    ) or exists (
      select from app_private.rematch_offers o
      where o.status='open' and at_time<o.deadline_at and (
        exists (select from app_private.match_players p where p.match_id=o.match_id and p.account_id=actor_id)
        or exists (select from app_private.rematch_watch w where w.match_id=o.match_id and w.account_id=actor_id
          and app_private.spectator_until(w.id,w.joined_at)>at_time)
      )
    )
  )
$$;

create function app_private.can_subscribe(topic text) returns boolean
language sql stable security definer set search_path=''
as $$
  select coalesce(topic=app_private.subscription_topic(b.account_id,statement_timestamp()),false)
  from app_private.auth_bindings b where b.auth_user_id=app_private.anonymous_auth_user()
$$;

create policy player_refresh_receive on realtime.messages for select to authenticated
  using (extension='broadcast' and topic=(select realtime.topic())
    and (select app_private.can_subscribe(realtime.topic())));
create policy forbid_client_refresh_send on realtime.messages as restrictive for insert to anon,authenticated
  with check (false);

-- The RPC role can append only private, empty refresh messages.
grant usage on schema realtime to app_rpc;
grant insert(topic,extension,payload,event,private) on realtime.messages to app_rpc;
create policy rpc_refresh_enqueue on realtime.messages for insert to app_rpc
  with check (extension='broadcast' and event='refresh' and private
    and payload='{}'::jsonb and topic collate "C" ~ '^binding:[0-9a-f-]{36}$');

create function app_private.enqueue_refresh(destination text) returns void
language sql volatile set search_path=''
as $$
  insert into realtime.messages(topic,extension,payload,event,private)
  values (destination,'broadcast','{}','refresh',true)
$$;

create function app_private.publish_refresh(accounts uuid[]) returns void
language plpgsql volatile set search_path=''
as $$
declare destination text;
begin
  for destination in
    select 'binding:' || topic_id from app_private.auth_bindings where account_id=any(accounts) order by topic_id
  loop
    begin
      perform app_private.enqueue_refresh(destination);
    exception when others then
      -- RPC state is authoritative. A failed Broadcast is recovered by polling.
      null;
    end;
  end loop;
end
$$;

create function app_private.refresh_match() returns trigger
language plpgsql set search_path=''
as $$
begin
  perform app_private.publish_refresh(array(
    select account_id from app_private.active_participations where match_id=new.id
  ));
  return null;
end
$$;

create function app_private.refresh_room() returns trigger
language plpgsql set search_path=''
as $$
begin
  perform app_private.publish_refresh(array(
    select account_id from app_private.active_participations where room_id=new.id
  ));
  return null;
end
$$;

create function app_private.refresh_participation() returns trigger
language plpgsql set search_path=''
as $$
begin
  if tg_op='DELETE' then
    perform app_private.publish_refresh(array[old.account_id]);
  else
    perform app_private.publish_refresh(array[new.account_id]);
  end if;
  return null;
end
$$;

create function app_private.refresh_rematch() returns trigger
language plpgsql set search_path=''
as $$
begin
  perform app_private.publish_refresh(array(
    select account_id from app_private.match_players where match_id=new.match_id
    union select account_id from app_private.rematch_watch where match_id=new.match_id
  ));
  return null;
end
$$;

create function app_private.refresh_incident() returns trigger
language plpgsql set search_path=''
as $$
begin
  update app_private.matches set state_version=state_version+1 where id=new.match_id and ended_at is null;
  return null;
end
$$;

create trigger refresh_match after update of state_version on app_private.matches
for each row when (old.state_version is distinct from new.state_version) execute function app_private.refresh_match();
create trigger refresh_room after update of state_version on app_private.rooms
for each row when (old.state_version is distinct from new.state_version) execute function app_private.refresh_room();
create trigger refresh_participation after insert or update of match_id or delete on app_private.active_participations
for each row execute function app_private.refresh_participation();
create trigger refresh_rematch after update on app_private.rematch_offers
for each row when (old is distinct from new) execute function app_private.refresh_rematch();
create trigger refresh_incident after insert or update on app_private.match_incidents
for each row execute function app_private.refresh_incident();

grant execute on function app_private.subscription_topic(uuid,timestamptz),
  app_private.enqueue_refresh(text),app_private.publish_refresh(uuid[]) to app_rpc;
grant execute on function app_private.can_subscribe(text) to authenticated;
grant create on schema app_private to app_rpc;
alter function app_private.can_subscribe(text) owner to app_rpc;
revoke create on schema app_private from app_rpc;

create or replace function app_private.bootstrap_profile(actor_id uuid,current_binding integer) returns jsonb
language sql volatile set search_path=''
as $$
  select app_private.actor_name(actor_id) || p.state ||
    jsonb_strip_nulls(jsonb_build_object('bindingGeneration',current_binding,
      'hasRecoveryKey',app_private.has_recovery_key(actor_id),
      'subscriptionTopic',app_private.subscription_topic(actor_id,p.at_time))) ||
    app_private.rematch_view(actor_id,(p.state->'lastResult'->>'matchId')::uuid,p.at_time)
  from (select at_time,app_private.participation_view(actor_id,at_time) state
    from (select clock_timestamp() at_time) t) p
$$;

grant create on schema api to app_rpc;
set role app_rpc;
create or replace function api.get_participation(payload jsonb) returns jsonb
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
  perform app_private.prepare_participant(actor.account_id,at_time);
  perform app_private.observe_match(
    (select match_id from app_private.active_participations where account_id=actor.account_id),at_time);
  return app_private.rpc_result('ok') || app_private.bootstrap_profile(actor.account_id,generation);
exception when others then return app_private.rpc_result('internal_error');
end;
$$;
reset role;
revoke create on schema api from app_rpc;
