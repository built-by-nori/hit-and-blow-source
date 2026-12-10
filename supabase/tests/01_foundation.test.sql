begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, pg_catalog;
select no_plan();

select has_schema('api', 'DB-09 Data API schema exists');
select has_schema('app_private', 'DB-09 application storage is private');
select has_table('app_private', 'auth_bindings', 'DB-01 authentication bindings exist');
select has_table('app_private', 'active_participations', 'T02 one participation per account');
select has_table('app_private', 'spectator_connections', 'T02 leases track separate connections');
select has_table('app_private', 'result_audience', 'DB-09 result ACL is stored independently');
select has_table('app_private', 'command_receipts', 'T02 command receipts have private storage');
select has_table('app_private', 'recovery_receipts', 'T02 recovery retries are scoped to auth ID');
select has_table('app_private', 'rate_limits', 'DB-11 window counters have private storage');

insert into auth.users (id, is_anonymous)
select ('10000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid, n <> 7
from generate_series(1, 7) as sample(n);

insert into app_private.accounts (id, public_user_id, registered_at)
select ('20000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid,
       case when n > 1 then 'Fixture' || n end,
       case when n > 1 then '2026-12-06T00:00:00Z'::timestamptz end
from generate_series(1, 5) as sample(n);

insert into app_private.auth_bindings (auth_user_id, account_id, generation) values
  ('10000000-0000-4000-8000-000000000001', '20000000-0000-4000-8000-000000000001', 1),
  ('10000000-0000-4000-8000-000000000002', '20000000-0000-4000-8000-000000000002', 2),
  ('10000000-0000-4000-8000-000000000003', '20000000-0000-4000-8000-000000000003', 1),
  ('10000000-0000-4000-8000-000000000004', '20000000-0000-4000-8000-000000000004', 1),
  ('10000000-0000-4000-8000-000000000005', '20000000-0000-4000-8000-000000000005', 1),
  ('10000000-0000-4000-8000-000000000006', '20000000-0000-4000-8000-000000000002', 1);

insert into app_private.matches (id, mode, state, phase_started_at, deadline_at)
values ('30000000-0000-4000-8000-000000000001', 'random', 'setup',
        '2026-12-06T00:00:00Z', '2026-12-06T00:01:00Z');
insert into app_private.matches (id, mode, state, ended_at, expires_at, end_reason)
values ('30000000-0000-4000-8000-000000000002', 'random', 'not_started',
        '2026-12-06T00:01:00Z', '2027-01-05T00:01:00Z', 'setup_timeout');

insert into app_private.match_players (match_id, slot, account_id, name_en, name_ja, rating)
select m.id, p.slot, p.account_id, p.label, p.label, 1500
from app_private.matches m
cross join (values
  (1, '20000000-0000-4000-8000-000000000002'::uuid, 'Player A'),
  (2, '20000000-0000-4000-8000-000000000003'::uuid, 'Player B')
) as p(slot, account_id, label);

insert into app_private.active_participations (id, account_id, role, match_id, joined_at) values
  ('40000000-0000-4000-8000-000000000001', '20000000-0000-4000-8000-000000000002',
   'player', '30000000-0000-4000-8000-000000000001', '2026-12-06T00:00:00Z'),
  ('40000000-0000-4000-8000-000000000002', '20000000-0000-4000-8000-000000000003',
   'player', '30000000-0000-4000-8000-000000000001', '2026-12-06T00:00:00Z'),
  ('40000000-0000-4000-8000-000000000003', '20000000-0000-4000-8000-000000000004',
   'spectator', '30000000-0000-4000-8000-000000000001', '2026-12-06T00:00:01Z');

insert into app_private.spectator_connections
  (participation_id, connection_id, auth_user_id, binding_generation, last_seen_at, expires_at)
values ('40000000-0000-4000-8000-000000000003', '50000000-0000-4000-8000-000000000001',
        '10000000-0000-4000-8000-000000000004', 1, '2026-12-06T00:00:01Z', '2026-12-06T00:00:11Z');
insert into app_private.result_audience (match_id, account_id, admitted_at)
values ('30000000-0000-4000-8000-000000000002', '20000000-0000-4000-8000-000000000004', '2026-12-06T00:00:01Z');

-- A disposable API exercises the same grants, identity and explicit projection as later RPCs.
grant create on schema api to app_rpc;
create function api.t02_public_fixture() returns text
language sql security definer set search_path = ''
as $$ select 'public'::text $$;
grant execute on function api.t02_public_fixture() to anon, authenticated;
alter function api.t02_public_fixture() owner to app_rpc;

create function api.t02_identity_fixture(p_generation integer, p_registered boolean)
returns table (reason api.reason_code)
language sql security definer set search_path = ''
as $$
  select context.reason from app_private.current_actor(p_generation, p_registered) as context
$$;
grant execute on function api.t02_identity_fixture(integer, boolean) to authenticated;
alter function api.t02_identity_fixture(integer, boolean) owner to app_rpc;

create function api.t02_match_fixture(p_generation integer, p_match text)
returns table (reason api.reason_code, match_role text)
language plpgsql security definer set search_path = ''
as $$
declare actor record;
declare target uuid := app_private.rpc_uuid(p_match);
begin
  if target is null then
    return query select 'invalid_input'::api.reason_code, null::text;
    return;
  end if;
  select * into actor from app_private.current_actor(p_generation, false);
  if actor.reason <> 'ok' then
    return query select actor.reason, null::text;
    return;
  end if;
  return query
    select case when p.role is null then 'forbidden'::api.reason_code else 'ok'::api.reason_code end, p.role::text
    from (select app_private.active_match_role(actor.account_id, target) as role) p;
end;
$$;
grant execute on function api.t02_match_fixture(integer, text) to authenticated;
alter function api.t02_match_fixture(integer, text) owner to app_rpc;
revoke create on schema api from app_rpc;

grant usage on schema extensions to anon, authenticated, app_operator;
do $$
declare tap_function regprocedure;
begin
  for tap_function in
    select p.oid::regprocedure
    from pg_proc p
    join pg_depend d on d.classid = 'pg_proc'::regclass and d.objid = p.oid and d.deptype = 'e'
    join pg_extension e on d.refclassid = 'pg_extension'::regclass and d.refobjid = e.oid
    where e.extname = 'pgtap' and not has_function_privilege('anon', p.oid, 'execute')
  loop
    execute format('grant execute on function %s to anon, authenticated, app_operator', tap_function);
  end loop;
end;
$$;
set local role anon;
select is(api.t02_public_fixture(), 'public', 'DB-01 public RPC needs no authentication');
select throws_ok('select * from api.t02_identity_fixture(1, false)', '42501', null, 'DB-09 anon cannot execute personal RPC');
select throws_ok('select * from app_private.accounts', '42501', null, 'DB-09 anon cannot read base tables');
reset role;

set local role authenticated;
set local request.jwt.claims = '{"role":"authenticated","is_anonymous":true,"sub":"10000000-0000-4000-8000-000000000001"}';
select is((select reason::text from api.t02_identity_fixture(1, false)), 'ok', 'DB-01 an unregistered anonymous subject is identifiable');
select is((select reason::text from api.t02_identity_fixture(1, true)), 'registration_required', 'DB-01 registered-only operations reject unregistered subjects');
select throws_ok('update app_private.accounts set participation_generation = 99', '42501', null, 'DB-09 authenticated cannot write base tables');
select throws_ok('select app_private.lock_admission()', '42501', null, 'DB-09 authenticated cannot call internal transition functions');
select throws_ok('select app_private.set_admission_limit(1)', '42501', null, 'DB-09 authenticated cannot use operator functions');

set local request.jwt.claims = '{"role":"authenticated","is_anonymous":true,"sub":"10000000-0000-4000-8000-000000000002"}';
select is((select reason::text from api.t02_identity_fixture(2, true)), 'ok', 'DB-01 registered current subject is authorized');
select is((select reason::text from api.t02_identity_fixture(1, false)), 'stale_binding', 'DB-06 current binding generation is required');
select is((select reason::text from api.t02_identity_fixture(null, false)), 'stale_binding', 'DB-09 commands require an expected generation');
select is((select match_role from api.t02_match_fixture(2, '30000000-0000-4000-8000-000000000001')), 'player', 'DB-09 current participant sees player role');
select is((select reason::text from api.t02_match_fixture(2, 'Fixture2')), 'invalid_input', 'DB-10 non-UUID returns only a reason and no raw input');

set local request.jwt.claims = '{"role":"authenticated","is_anonymous":true,"sub":"10000000-0000-4000-8000-000000000004"}';
select is((select match_role from api.t02_match_fixture(1, '30000000-0000-4000-8000-000000000001')), 'spectator', 'DB-09 current spectator sees spectator role');
set local request.jwt.claims = '{"role":"authenticated","is_anonymous":true,"sub":"10000000-0000-4000-8000-000000000005"}';
select is((select reason::text from api.t02_match_fixture(1, '30000000-0000-4000-8000-000000000001')), 'forbidden', 'DB-09 unrelated account gets no match projection');
set local request.jwt.claims = '{"role":"authenticated","sub":"10000000-0000-4000-8000-000000000007"}';
select is((select reason::text from api.t02_identity_fixture(1, false)), 'auth_required', 'DB-01 missing anonymous claim fails authorization');
reset role;

set local role app_operator;
select is(app_private.set_admission_limit(0)::text, 'ok', 'DB-09 operator can set the project admission limit');
select is(app_private.set_admission_limit(51)::text, 'invalid_input', 'T02 operator cannot exceed 50');
select throws_ok('select * from app_private.accounts', '42501', null, 'DB-09 operator uses dedicated functions');
reset role;
select is((select max_participants from app_private.admission_settings), 0, 'T02 a guarded settings update preserves existing participants');
select is((select count(*)::integer from app_private.active_participations), 3, 'T02 lowering the limit does not evict participants');

select ok(not exists (
  select from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'app_private' and c.relkind = 'r' and not c.relrowsecurity
), 'DB-09 every private application base table uses RLS');
select ok(not exists (
  select from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('api', 'app_private') and p.prosecdef
    and (pg_get_userbyid(p.proowner) <> case
      when n.nspname='api' and p.proname='api_probe' then 'app_probe' else 'app_rpc' end
      or ('search_path=""' = any(p.proconfig)) is not true)
), 'DB-09 definer functions use the dedicated owner and empty search path');
select ok((select count(*)=2 and bool_and(not rolcanlogin and not rolbypassrls)
  from pg_roles where rolname in ('app_rpc','app_probe')), 'DB-09 definer owners cannot log in or bypass RLS');

select throws_ok($$insert into app_private.active_participations (account_id, role, random_wait_id, joined_at)
 values ('20000000-0000-4000-8000-000000000002', 'player', gen_random_uuid(), now())$$,
 '23505', null, 'DB-17 even a second binding cannot create another participation for one account');
select is(app_private.result_match_role('20000000-0000-4000-8000-000000000004', '30000000-0000-4000-8000-000000000002',
 '2027-01-05T00:00:59.999Z')::text, 'spectator', 'DB-09 result grant comes from final audience before expiry');
select is(app_private.result_match_role('20000000-0000-4000-8000-000000000002', '30000000-0000-4000-8000-000000000002',
 '2027-01-05T00:01:00Z')::text, null::text, 'DB-09 result grant closes exactly at expiry');
select is(app_private.result_match_role('20000000-0000-4000-8000-000000000005', '30000000-0000-4000-8000-000000000002',
 '2026-12-06T00:02:00Z')::text, null::text, 'DB-09 unrelated account has no result grant');

select ok(app_private.lock_admission() >= transaction_timestamp(), 'DB-10 DB clock sampled after entering admission guard');
select is(app_private.phase_deadline('setup', '2026-12-06T00:00:01Z'), '2026-12-06T00:01:01Z'::timestamptz, 'DB-22 setup takes its transition clock');
select is(app_private.phase_deadline('playing', '2026-12-06T00:01:02Z'), '2026-12-06T00:02:32Z'::timestamptz, 'DB-22 turn takes its separate transition clock');
select ok(app_private.before_deadline('2026-12-06T00:00:59.999Z', '2026-12-06T00:01:00Z'), 'DB-23 one ms before deadline is eligible');
select ok(not app_private.before_deadline('2026-12-06T00:01:00Z', '2026-12-06T00:01:00Z'), 'DB-23 exact deadline is ineligible');
select ok(not app_private.before_deadline('2026-12-06T00:01:00.001Z', '2026-12-06T00:01:00Z'), 'DB-23 one ms after deadline is ineligible');

select ok(app_private.rpc_digits('"012"'), 'DB-10 distinct ASCII digits preserve leading zero');
select ok(not app_private.rpc_digits('123') and not app_private.rpc_digits('"００１"') and not app_private.rpc_digits('"001"'),
 'DB-10 numeric JSON, non-ASCII and duplicates are invalid');
select ok(app_private.rpc_payload('{"mode":"random"}', 64, array['mode']), 'DB-10 accepts a small payload with allowed keys');
select ok(not app_private.rpc_payload('{"at":"2026-12-06"}', 64, array['mode'])
   and not app_private.rpc_payload('{"mode":"random"}', 4, array['mode']),
 'DB-10 rejects unrecognized arguments and oversized input');
select ok(
  (select count(*) = 2 from pg_db_role_setting settings
    join pg_roles r on r.oid = settings.setrole
    cross join lateral unnest(settings.setconfig) cfg
    where r.rolname = 'authenticator'
      and cfg in ('log_parameter_max_length=0', 'log_parameter_max_length_on_error=0')),
  'DB-10 SQL parameter logging is disabled for PostgREST connections'
);

-- Verify limits for both recovery subjects independently and isolate the other groups.
do $$
declare i integer;
begin
  for i in 1..5 loop
    perform app_private.take_rate_limit('recovery_preview', '10000000-0000-4000-8000-000000000001',
      '20000000-0000-4000-8000-000000000001', '2026-12-06T00:00:00Z');
  end loop;
end;
$$;
select is(app_private.take_rate_limit('recovery_preview', '10000000-0000-4000-8000-000000000001',
  '20000000-0000-4000-8000-000000000002', '2026-12-06T00:09:59.999Z')::text, 'rate_limited', 'DB-11 recovery auth-ID bucket is enforced');
select is(app_private.take_rate_limit('recovery_preview', '10000000-0000-4000-8000-000000000006',
  '20000000-0000-4000-8000-000000000001', '2026-12-06T00:09:59.999Z')::text, 'rate_limited', 'DB-11 recovery account bucket is enforced across bindings');
select is(app_private.take_rate_limit('recovery_preview', '10000000-0000-4000-8000-000000000001',
  '20000000-0000-4000-8000-000000000001', '2026-12-06T00:10:00Z')::text, 'ok', 'DB-11 recovery retries at the window boundary');

create function pg_temp.rate_boundary(
  group_name app_private.rate_group, capacity integer, duration interval
) returns boolean language plpgsql as $$
declare i integer;
declare actor uuid := '20000000-0000-4000-8000-000000000001';
declare auth_id uuid := '10000000-0000-4000-8000-000000000001';
declare first_at timestamptz := '2026-12-06T00:00:00Z';
begin
  for i in 1..capacity loop
    if app_private.take_rate_limit(group_name, auth_id, actor, first_at) <> 'ok' then
      return false;
    end if;
  end loop;
  return app_private.take_rate_limit(group_name, auth_id, actor, first_at + duration - interval '1 millisecond') = 'rate_limited'
     and app_private.take_rate_limit(group_name, auth_id, actor, first_at + duration) = 'ok';
end;
$$;
select ok(pg_temp.rate_boundary('name_candidate', 30, interval '1 minute'), 'DB-11 name candidates 30 per minute');
select ok(pg_temp.rate_boundary('admission', 10, interval '1 minute'), 'DB-11 admission commands 10 per minute');
select ok(pg_temp.rate_boundary('recovery_issue', 3, interval '10 minutes'), 'DB-11 recovery issue 3 per ten minutes');
select ok(pg_temp.rate_boundary('match_command', 20, interval '10 seconds'), 'DB-11 match changes 20 per ten seconds');

-- Permission defaults and RLS are independent checks.
create function api.t02_ungranted_fixture() returns boolean language sql as $$ select true $$;
select ok(not has_function_privilege('anon', 'api.t02_ungranted_fixture()', 'execute')
   and not has_function_privilege('authenticated', 'api.t02_ungranted_fixture()', 'execute'),
 'DB-09 an API function requires an explicit execute grant');
grant usage on schema app_private to authenticated;
grant select on app_private.accounts to authenticated;
set local role authenticated;
select is((select count(*)::integer from app_private.accounts), 0, 'DB-09 RLS denies rows even with a table grant');
reset role;

insert into app_private.command_receipts (
  account_id, auth_user_id, binding_generation, operation_id, operation_kind,
  target_id, match_id, result_id, result_version, accepted_at
) values (
  '20000000-0000-4000-8000-000000000002', '10000000-0000-4000-8000-000000000002', 2,
  '60000000-0000-4000-8000-000000000001', 'fixture_command',
  '30000000-0000-4000-8000-000000000001', '30000000-0000-4000-8000-000000000001',
  '30000000-0000-4000-8000-000000000001', 1, '2026-12-06T00:00:01Z'
);
select is((select reason::text from app_private.find_command_receipt(
  '20000000-0000-4000-8000-000000000002', '10000000-0000-4000-8000-000000000002', 2,
  '60000000-0000-4000-8000-000000000001', 'fixture_command', '30000000-0000-4000-8000-000000000001'
)), 'ok', 'DB-29 accepted operation can be found for the same scope');
select ok((select reason = 'operation_conflict' and result_id is null and result_version is null
  from app_private.find_command_receipt(
    '20000000-0000-4000-8000-000000000002', '10000000-0000-4000-8000-000000000002', 1,
    '60000000-0000-4000-8000-000000000001', 'fixture_command', '30000000-0000-4000-8000-000000000001'
  )), 'DB-29 an old generation cannot get an accepted result reference');
select ok((select reason = 'operation_conflict' and result_id is null
  from app_private.find_command_receipt(
    '20000000-0000-4000-8000-000000000002', '10000000-0000-4000-8000-000000000002', 2,
    '60000000-0000-4000-8000-000000000001', 'different_command', '30000000-0000-4000-8000-000000000001'
  )), 'DB-29 a different operation cannot use the same receipt');

insert into app_private.recovery_receipts (auth_user_id, operation_id, binding_generation, accepted_at) values
  ('10000000-0000-4000-8000-000000000002', '60000000-0000-4000-8000-000000000001', 2, '2026-12-06T00:00:01Z'),
  ('10000000-0000-4000-8000-000000000006', '60000000-0000-4000-8000-000000000001', 1, '2026-12-06T00:00:01Z');
select is((select count(*)::integer from app_private.recovery_receipts), 2, 'DB-07 restore receipts are unique by auth ID and operation ID');

select * from finish();
rollback;
