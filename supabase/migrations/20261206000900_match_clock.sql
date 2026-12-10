create type app_private.probe_outcome as enum ('pending', 'succeeded', 'failed', 'missing');

create table app_private.api_probe_runs (
  nonce uuid primary key,
  request_id bigint not null unique,
  sent_at timestamptz not null,
  verified_at timestamptz check (verified_at between sent_at and sent_at+interval '10 seconds'),
  responded_at timestamptz check (responded_at >= sent_at),
  outcome app_private.probe_outcome not null default 'pending',
  check (outcome<>'succeeded' or verified_at is not null)
);
create index api_probe_runs_sent_idx on app_private.api_probe_runs(sent_at);

create table app_private.match_clock (
  singleton boolean primary key default true check (singleton),
  last_completed_at timestamptz
);
insert into app_private.match_clock default values;

-- Only the scheduler's database role supplies this project's public API key.
create table app_private.probe_settings (
  singleton boolean primary key default true check (singleton),
  project_ref text collate "C" not null check (project_ref ~ '^[a-z0-9]{20}$'),
  publishable_key text collate "C" not null check (publishable_key ~ '^sb_publishable_[A-Za-z0-9_-]+$')
);

do $$
begin
  if not exists (select from pg_catalog.pg_roles where rolname='app_probe') then
    create role app_probe nologin noinherit nobypassrls;
  end if;
end;
$$;
grant app_probe to postgres with set true, inherit false;
grant usage on schema api, app_private to app_probe;

alter table app_private.api_probe_runs enable row level security;
alter table app_private.match_clock enable row level security;
alter table app_private.probe_settings enable row level security;
create policy app_rpc_observations on app_private.api_probe_runs to app_rpc using (true) with check (true);
create policy app_rpc_read on app_private.match_clock for select to app_rpc using (true);
create policy probe_verification on app_private.api_probe_runs to app_probe using (true) with check (true);
grant select on app_private.api_probe_runs, app_private.match_clock to app_rpc;
grant update(outcome,responded_at) on app_private.api_probe_runs to app_rpc;
grant select (nonce,sent_at,verified_at,outcome), update(verified_at) on app_private.api_probe_runs to app_probe;

create function api.api_probe(token text) returns boolean
language plpgsql volatile security definer set search_path = ''
as $$
declare
  matched uuid;
  verified timestamptz;
begin
  if token is null or octet_length(token)<>36
    or token collate "C" !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  then return false; end if;
  select nonce into matched from app_private.api_probe_runs
  where nonce=token::uuid and outcome='pending' and verified_at is null for update;
  if not found then return false; end if;
  verified := clock_timestamp();
  update app_private.api_probe_runs set verified_at=verified
  where nonce=matched and verified between sent_at and sent_at+interval '10 seconds';
  return found;
exception when others then return false;
end;
$$;
grant execute on function api.api_probe(text) to anon;
grant create on schema api to app_probe;
alter function api.api_probe(text) owner to app_probe;
revoke create on schema api from app_probe;

create function app_private.dispatch_api_probe() returns void
language plpgsql volatile set search_path = ''
as $$
declare
  configuration app_private.probe_settings;
  token uuid := gen_random_uuid();
  sent timestamptz := clock_timestamp();
  request bigint;
begin
  select * into configuration from app_private.probe_settings;
  if not found then return; end if;
  request := net.http_post(
    url := 'https://' || configuration.project_ref || '.supabase.co/rest/v1/rpc/api_probe',
    body := jsonb_build_object('token',token),
    headers := jsonb_build_object('apikey',configuration.publishable_key,'Content-Profile','api',
      'Content-Type','application/json'),
    timeout_milliseconds := 5000);
  insert into app_private.api_probe_runs(nonce,request_id,sent_at) values(token,request,sent);
end;
$$;

-- pg_net timestamps a response with its worker transaction start. The RPC
-- write supplies the observation time; the response confirms delivery.
create view app_private.probe_http_outcomes as
select id,created, status_code=200 and timed_out is not true and error_msg is null
  and btrim(content)='true' as accepted
from net._http_response;
grant select on app_private.probe_http_outcomes to app_rpc;

create function app_private.collect_probe_results(observed_at timestamptz) returns void
language sql volatile set search_path = ''
as $$
  update app_private.api_probe_runs p set responded_at=observed_at, outcome=case
    when r.accepted and p.verified_at between p.sent_at and least(observed_at,p.sent_at+interval '10 seconds')
      and r.created between p.sent_at and p.sent_at+interval '10 seconds'
    then 'succeeded'::app_private.probe_outcome else 'failed'::app_private.probe_outcome end
  from app_private.probe_http_outcomes r
  where p.outcome='pending' and r.id=p.request_id and p.sent_at<=observed_at and r.created<=observed_at;

  update app_private.api_probe_runs set outcome='missing'
  where outcome='pending' and observed_at>sent_at+interval '10 seconds';
$$;

-- An expired phase needs a successful observation at/after the original
-- deadline and continuous observations up to that success.
create function app_private.inspect_match_deadline(
  game app_private.matches, observed_at timestamptz, synthetic_transition timestamptz default null
) returns api.reason_code
language plpgsql volatile set search_path = ''
as $$
declare
  incident app_private.match_incidents;
  baseline timestamptz;
  previous_success timestamptz;
  first_late_success timestamptz;
  horizon timestamptz;
  last_cron timestamptz;
  missed_since timestamptz;
  probe record;
  past_deadline boolean;
  pending boolean;
  failed_probe boolean;
begin
  if game.ended_at is not null then return 'stale_state'; end if;
  select * into incident from app_private.match_incidents
  where match_id=game.id and turn_no=game.turn_no and phase_started_at=game.phase_started_at;
  if incident.confirmed_through is null and incident.kind in ('management','inconsistent') then
    return 'unavailable';
  end if;
  perform app_private.verify_match_state(game);
  past_deadline := not app_private.before_deadline(observed_at,game.deadline_at);

  if incident.incident_id is not null and incident.confirmed_through is null then
    if past_deadline then return 'unavailable'; else return 'ok'; end if;
  end if;

  baseline := greatest(game.phase_started_at,incident.confirmed_through);
  if baseline<game.deadline_at then
    select last_completed_at into last_cron from app_private.match_clock;
    if last_cron is not null and observed_at-greatest(last_cron,incident.confirmed_through)>=interval '60 seconds' then
      perform app_private.record_match_incident(game,'cron_gap',greatest(baseline,last_cron),observed_at);
      if past_deadline then return 'unavailable'; else return 'ok'; end if;
    end if;

    select min(verified_at) into first_late_success from app_private.api_probe_runs
    where outcome='succeeded' and verified_at between game.deadline_at and observed_at;
    horizon := coalesce(first_late_success,observed_at);
    previous_success := baseline;

    for probe in select verified_at from app_private.api_probe_runs
      where outcome='succeeded' and verified_at between baseline and horizon order by verified_at
    loop
      if probe.verified_at-previous_success>interval '10 seconds' then
        missed_since := previous_success;
        exit;
      end if;
      previous_success := probe.verified_at;
    end loop;
    if horizon-previous_success>interval '10 seconds' then
      missed_since := coalesce(missed_since,previous_success);
    end if;

    select * into probe from app_private.api_probe_runs
    where outcome in ('failed','missing') and sent_at<=horizon and
      ((incident.confirmed_through is null and coalesce(responded_at,sent_at+interval '10 seconds')>=baseline)
        or sent_at>=baseline) and coalesce(responded_at,sent_at+interval '10 seconds')<=observed_at
    order by sent_at limit 1;
    failed_probe := found;
    if failed_probe then
      perform app_private.record_match_incident(game,
        (case when probe.outcome='failed' then 'api_failure' else 'api_gap' end)::app_private.incident_kind,
        greatest(baseline,probe.sent_at),observed_at);
    elsif missed_since is not null then
      perform app_private.record_match_incident(game,'api_gap',missed_since,observed_at);
    end if;

    if not past_deadline then return 'ok'; end if;
    if failed_probe or missed_since is not null or first_late_success is null then
      return 'unavailable';
    end if;
    select exists (select from app_private.api_probe_runs
      where outcome='pending' and sent_at<=horizon and sent_at+interval '10 seconds'>=baseline
        and (incident.confirmed_through is null or sent_at>=baseline)) into pending;
    if pending then return 'unavailable'; end if;
  elsif not past_deadline then
    return 'ok';
  end if;

  if game.state='setup' then
    perform app_private.finish_match(game.id,'setup_timeout',null,game.deadline_at,
      coalesce(synthetic_transition,clock_timestamp()));
  else
    perform app_private.finish_match(game.id,'turn_timeout',(3-game.turn_slot)::smallint,game.deadline_at,
      coalesce(synthetic_transition,clock_timestamp()));
  end if;
  return 'expired';
end;
$$;

create function app_private.manage_match(
  action text, target uuid, expected_state app_private.match_state, expected_turn integer,
  expected_started_at timestamptz, evidence uuid, confirmed_through_at timestamptz,
  synthetic_time timestamptz default null
) returns jsonb
language plpgsql volatile set search_path = ''
as $$
declare
  received_at timestamptz := app_private.lock_admission();
  game app_private.matches;
  incident app_private.match_incidents;
  decision api.reason_code;
begin
  received_at := coalesce(synthetic_time,received_at);
  if action is null or action not in ('hold','resume','void') or target is null then
    return app_private.rpc_result('invalid_input');
  end if;
  if action='hold' and (evidence is not null or confirmed_through_at is not null)
    or action='void' and confirmed_through_at is not null
  then return app_private.rpc_result('invalid_input'); end if;

  perform app_private.lock_match_accounts(target);
  select * into game from app_private.matches where id=target for update;
  if not found or game.ended_at is not null or (game.state,game.turn_no,game.phase_started_at)
    is distinct from (expected_state,expected_turn,expected_started_at)
  then return app_private.rpc_result('stale_state'); end if;

  if action='hold' then
    perform app_private.record_match_incident(game,'management',game.phase_started_at,received_at);
    return app_private.rpc_result('ok') || jsonb_build_object('incidentId',(
      select incident_id from app_private.match_incidents where match_id=target and turn_no=game.turn_no));
  end if;
  select * into incident from app_private.match_incidents where match_id=target and turn_no=expected_turn
    and phase_started_at=expected_started_at and incident_id=evidence and confirmed_through is null;
  if not found then return app_private.rpc_result('stale_state'); end if;

  if action='void' then
    perform app_private.finish_match(target,'system_failure',null,received_at,received_at);
    return app_private.rpc_result('ok');
  end if;
  if confirmed_through_at is null or confirmed_through_at not between incident.detected_at and received_at
  then return app_private.rpc_result('invalid_input'); end if;

  begin
    update app_private.match_incidents set confirmed_through=confirmed_through_at
    where match_id=target and turn_no=expected_turn;
    perform app_private.collect_probe_results(received_at);
    decision := app_private.inspect_match_deadline(game,received_at,synthetic_time);
    if decision='unavailable' then
      return app_private.rpc_result(decision)||jsonb_build_object('status','checking');
    end if;
    if decision='ok' then update app_private.matches set state_version=state_version+1 where id=target; end if;
    return app_private.rpc_result('ok');
  exception when sqlstate 'HB001' then
    perform app_private.record_match_incident(game,'inconsistent',game.phase_started_at,received_at);
    return app_private.rpc_result('unavailable')||jsonb_build_object('status','checking');
  end;
end;
$$;

create function app_private.control_match(
  action text, target uuid, expected_state app_private.match_state, expected_turn integer,
  expected_started_at timestamptz, evidence uuid, confirmed_through timestamptz
) returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
begin
  return app_private.manage_match(action,target,expected_state,expected_turn,expected_started_at,evidence,confirmed_through);
exception when others then return app_private.rpc_result('internal_error');
end;
$$;
grant execute on function app_private.collect_probe_results(timestamptz),
  app_private.inspect_match_deadline(app_private.matches,timestamptz,timestamptz),
  app_private.manage_match(text,uuid,app_private.match_state,integer,timestamptz,uuid,timestamptz,timestamptz)
  to app_rpc;
grant execute on function app_private.control_match(text,uuid,app_private.match_state,integer,timestamptz,uuid,timestamptz)
  to app_operator;
grant create on schema app_private to app_rpc;
alter function app_private.control_match(text,uuid,app_private.match_state,integer,timestamptz,uuid,timestamptz) owner to app_rpc;
revoke create on schema app_private from app_rpc;

create function app_private.maintain_waits_at(at_time timestamptz, synthetic_transition timestamptz default null) returns void
language plpgsql volatile set search_path = ''
as $$
begin
  perform app_private.expire_waits(at_time);
  perform app_private.pair_random(at_time,synthetic_transition);
  delete from app_private.wait_notices where expires_at<=at_time;
  delete from app_private.command_receipts
  where admission_generation is not null and accepted_at<=at_time-interval '24 hours';
  delete from app_private.rooms where closed_at<=at_time-interval '24 hours';
end;
$$;

create function app_private.maintain_match_clock(synthetic_time timestamptz default null) returns void
language plpgsql volatile set search_path = ''
as $$
declare
  observed_at timestamptz := app_private.lock_admission();
  game app_private.matches;
begin
  observed_at := coalesce(synthetic_time,observed_at);
  perform app_private.collect_probe_results(observed_at);
  perform app_private.lock_accounts(array(
    select account_id from app_private.active_participations
    union select account_id from app_private.match_players p join app_private.matches m on p.match_id=m.id
      where m.state in ('setup','playing')));
  perform app_private.maintain_waits_at(observed_at,synthetic_time);
  for game in select * from app_private.matches where state in ('setup','playing') order by id for update loop
    begin
      perform app_private.inspect_match_deadline(game,observed_at,synthetic_time);
    exception when sqlstate 'HB001' then
      perform app_private.record_match_incident(game,'inconsistent',game.phase_started_at,observed_at);
    end;
  end loop;
  if exists (select from app_private.matches where state in ('setup','playing')) then
    perform app_private.dispatch_api_probe();
  end if;
  -- Keep the evidence window of each unresolved current phase. A probe can
  -- overlap its start even when sent earlier.
  delete from app_private.api_probe_runs p
  where p.sent_at<observed_at-interval '2 minutes' and not exists (
    select from app_private.matches m
    join app_private.match_incidents i
      on (i.match_id,i.turn_no,i.phase_started_at)=(m.id,m.turn_no,m.phase_started_at)
    where m.state in ('setup','playing') and i.confirmed_through is null
      and p.sent_at<=greatest(m.deadline_at,i.detected_at)
      and greatest(p.sent_at+interval '10 seconds',p.responded_at)>=i.phase_started_at
  );
  update app_private.match_clock set last_completed_at=coalesce(synthetic_time,clock_timestamp());
exception when others then
  raise exception 'match maintenance failed';
end;
$$;

select cron.unschedule('hit-and-blow-wait-maintenance');
drop function app_private.maintain_waits();
select cron.schedule('hit-and-blow-match-maintenance','5 seconds','select app_private.maintain_match_clock()');
