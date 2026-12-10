-- These roles are cluster-level and survive a local database reset.
do $$
begin
  if not exists (select from pg_catalog.pg_roles where rolname = 'app_rpc') then
    create role app_rpc nologin noinherit nobypassrls;
  end if;
  if not exists (select from pg_catalog.pg_roles where rolname = 'app_operator') then
    create role app_operator nologin noinherit nobypassrls;
  end if;
end;
$$;

-- PostgreSQL grants the role creator ADMIN but not SET automatically.
grant app_rpc, app_operator to postgres with set true, inherit false;

create schema app_private;
revoke all on schema app_private from public, anon, authenticated, service_role;
grant usage on schema app_private to app_rpc, app_operator;
grant usage on schema api to app_rpc;

-- PUBLIC's implicit EXECUTE is global; schema-local defaults cannot revoke it.
alter default privileges for role postgres
  revoke execute on functions from public, anon, authenticated, service_role;
alter default privileges for role postgres in schema api, app_private
  revoke all on tables from public, anon, authenticated, service_role;
alter default privileges for role postgres in schema api, app_private
  revoke all on sequences from public, anon, authenticated, service_role;

-- PostgREST connects as authenticator before setting the request role.
alter role authenticator set pgrst.db_schemas = 'api';
alter role authenticator set log_parameter_max_length = 0;
alter role authenticator set log_parameter_max_length_on_error = 0;

create type api.reason_code as enum (
  'ok', 'invalid_input', 'auth_required', 'registration_required', 'stale_binding',
  'forbidden', 'not_found', 'expired', 'stale_state', 'operation_conflict',
  'full', 'unavailable', 'rate_limited', 'internal_error'
);
revoke all on type api.reason_code from public;
grant usage on type api.reason_code to anon, authenticated, app_rpc, app_operator;

create type app_private.match_mode as enum ('room', 'random');
create type app_private.match_state as enum ('setup', 'playing', 'finished', 'not_started', 'void');
create type app_private.match_end_reason as enum (
  'solved', 'draw', 'forfeit', 'turn_timeout', 'setup_timeout', 'setup_cancelled', 'system_failure'
);
create type app_private.participation_role as enum ('player', 'spectator');
create type app_private.rate_subject as enum ('auth', 'account');
create type app_private.rate_group as enum (
  'recovery_preview', 'name_candidate', 'admission', 'recovery_issue', 'match_command'
);

create table app_private.accounts (
  id uuid primary key default gen_random_uuid(),
  public_user_id text collate "C" unique,
  registered_at timestamptz,
  participation_generation integer not null default 1 check (participation_generation > 0),
  last_ended_match_id uuid,
  last_random_opponent_id uuid references app_private.accounts(id) on delete set null,
  check ((registered_at is null) = (public_user_id is null)),
  check (last_random_opponent_id <> id)
);

create table app_private.auth_bindings (
  auth_user_id uuid primary key references auth.users(id) on delete cascade,
  account_id uuid not null references app_private.accounts(id),
  generation integer not null default 1 check (generation > 0)
);
create index auth_bindings_account_idx on app_private.auth_bindings(account_id);

create table app_private.admission_settings (
  singleton boolean primary key default true check (singleton),
  max_participants integer not null default 50 check (max_participants between 0 and 50)
);
insert into app_private.admission_settings default values;

-- The room and wait tables arrive in T04 and add FKs for their references.
create table app_private.matches (
  id uuid primary key default gen_random_uuid(),
  mode app_private.match_mode not null,
  room_id uuid,
  state app_private.match_state not null,
  state_version bigint not null default 1 check (state_version > 0),
  turn_no integer not null default 0 check (turn_no >= 0),
  turn_slot smallint check (turn_slot in (1, 2)),
  final_turn boolean not null default false,
  phase_started_at timestamptz,
  deadline_at timestamptz,
  started_at timestamptz,
  ended_at timestamptz,
  expires_at timestamptz,
  end_reason app_private.match_end_reason,
  winner_slot smallint check (winner_slot in (1, 2)),
  check (mode = 'room' or room_id is null),
  check ((phase_started_at is null) = (deadline_at is null)),
  check (deadline_at > phase_started_at),
  check (state not in ('setup', 'playing') or deadline_at is not null),
  check (state <> 'playing' or (turn_no > 0 and turn_slot is not null and started_at is not null)),
  check (state <> 'setup' or (turn_no = 0 and turn_slot is null and started_at is null)),
  check ((state in ('finished', 'not_started', 'void')) = (ended_at is not null)),
  check ((ended_at is null) = (expires_at is null)),
  check (expires_at > ended_at),
  check ((ended_at is null) = (end_reason is null)),
  check (state <> 'finished' or end_reason in ('solved', 'draw', 'forfeit', 'turn_timeout')),
  check (state <> 'not_started' or end_reason in ('setup_timeout', 'setup_cancelled')),
  check (state <> 'void' or end_reason = 'system_failure'),
  check ((state = 'finished' and end_reason <> 'draw') is not distinct from (winner_slot is not null))
);
create index matches_deadline_idx on app_private.matches(deadline_at, id) where state in ('setup', 'playing');
create index matches_expiry_idx on app_private.matches(expires_at, id) where expires_at is not null;
create index matches_room_idx on app_private.matches(room_id) where room_id is not null;

alter table app_private.accounts
  add foreign key (last_ended_match_id) references app_private.matches(id) on delete set null;

create table app_private.match_players (
  match_id uuid not null references app_private.matches(id) on delete cascade,
  slot smallint not null check (slot in (1, 2)),
  account_id uuid not null references app_private.accounts(id),
  name_en text not null,
  name_ja text not null,
  rating integer,
  primary key (match_id, slot),
  unique (match_id, account_id)
);

alter table app_private.matches
  add foreign key (id, turn_slot) references app_private.match_players(match_id, slot) deferrable initially deferred,
  add foreign key (id, winner_slot) references app_private.match_players(match_id, slot) deferrable initially deferred;

create table app_private.active_participations (
  account_id uuid primary key references app_private.accounts(id),
  id uuid not null default gen_random_uuid() unique,
  role app_private.participation_role not null,
  match_id uuid references app_private.matches(id) on delete cascade,
  room_id uuid,
  random_wait_id uuid,
  joined_at timestamptz not null,
  absent_since timestamptz,
  unique (id, role),
  check (num_nonnulls(match_id, room_id, random_wait_id) = 1),
  check (role = 'spectator' or absent_since is null),
  check (role = 'player' or random_wait_id is null)
);
create index active_participations_match_idx on app_private.active_participations(match_id, role);
create index active_participations_room_idx on app_private.active_participations(room_id, role);
create index active_participations_absence_idx on app_private.active_participations(absent_since) where absent_since is not null;

create table app_private.spectator_connections (
  participation_id uuid not null,
  role app_private.participation_role not null default 'spectator' check (role = 'spectator'),
  connection_id uuid not null,
  auth_user_id uuid not null references app_private.auth_bindings(auth_user_id) on delete cascade,
  binding_generation integer not null check (binding_generation > 0),
  last_seen_at timestamptz not null,
  expires_at timestamptz not null check (expires_at > last_seen_at),
  primary key (participation_id, connection_id),
  foreign key (participation_id, role) references app_private.active_participations(id, role) on delete cascade
);
create index spectator_connections_expiry_idx on app_private.spectator_connections(expires_at);

create table app_private.result_audience (
  match_id uuid not null references app_private.matches(id) on delete cascade,
  account_id uuid not null references app_private.accounts(id),
  admitted_at timestamptz not null,
  primary key (match_id, account_id)
);

create table app_private.command_receipts (
  account_id uuid not null references app_private.accounts(id),
  operation_id uuid not null,
  auth_user_id uuid not null references app_private.auth_bindings(auth_user_id) on delete cascade,
  binding_generation integer not null check (binding_generation > 0),
  operation_kind text not null check (octet_length(operation_kind) between 1 and 63),
  target_id uuid,
  match_id uuid references app_private.matches(id) on delete cascade,
  result_id uuid,
  result_version bigint check (result_version > 0),
  accepted_at timestamptz not null,
  primary key (account_id, operation_id)
);
create index command_receipts_match_idx on app_private.command_receipts(match_id) where match_id is not null;
create index command_receipts_accepted_idx on app_private.command_receipts(accepted_at);

create table app_private.recovery_receipts (
  auth_user_id uuid not null references app_private.auth_bindings(auth_user_id) on delete cascade,
  operation_id uuid not null,
  binding_generation integer not null check (binding_generation > 0),
  accepted_at timestamptz not null,
  primary key (auth_user_id, operation_id)
);
create index recovery_receipts_accepted_idx on app_private.recovery_receipts(accepted_at);

create table app_private.rate_limits (
  subject_kind app_private.rate_subject not null,
  subject_id uuid not null,
  rate_group app_private.rate_group not null,
  window_started_at timestamptz not null,
  attempts integer not null check (attempts >= 0),
  primary key (subject_kind, subject_id, rate_group)
);
create index rate_limits_started_idx on app_private.rate_limits(window_started_at);

-- Only the definer role can access application rows through RLS.
do $$
declare relation name;
begin
  foreach relation in array array[
    'accounts', 'auth_bindings', 'admission_settings', 'matches', 'match_players',
    'active_participations', 'spectator_connections', 'result_audience',
    'command_receipts', 'recovery_receipts', 'rate_limits'
  ]::name[] loop
    execute format('alter table app_private.%I enable row level security', relation);
    execute format('create policy app_rpc_access on app_private.%I to app_rpc using (true) with check (true)', relation);
  end loop;
end;
$$;
grant select, insert, update, delete on all tables in schema app_private to app_rpc;
