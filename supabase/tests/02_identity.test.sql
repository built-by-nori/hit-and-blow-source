begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, pg_catalog;
select no_plan();

grant usage on schema extensions to anon, authenticated;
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
    execute format('grant execute on function %s to anon, authenticated', tap_function);
  end loop;
end;
$$;

create function pg_temp.auth_id(n integer) returns uuid language sql immutable
return ('11000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid;

create function pg_temp.as_user(n integer, anonymous boolean default true) returns void language sql
as $$
  select set_config('request.jwt.claims', jsonb_build_object(
    'sub', pg_temp.auth_id(n), 'role', 'authenticated', 'is_anonymous', anonymous)::text, true)
$$;

grant execute on function pg_temp.auth_id(integer), pg_temp.as_user(integer,boolean) to authenticated;

insert into auth.users (id, is_anonymous)
select pg_temp.auth_id(n), n <> 3 from generate_series(1, 6) n;

create temporary table samples (label text primary key, response jsonb);
grant all on samples to authenticated, anon;

set local role anon;
insert into samples values ('dictionary', api.name_dictionary());
select is((select response->>'version' from samples where label = 'dictionary'), '1', 'DB-02 public dictionary is versioned');
reset role;

select is((select array_agg(n order by category) from (
  select word->>'category' category, count(*) n from samples, jsonb_array_elements(response->'words') word
  where label = 'dictionary' group by word->>'category'
) grouped), array[50,50,50]::bigint[], 'DB-02 three categories with 50 words each');
select is((select array_agg(word->>'connectedJa' order by word->>'id')
  from samples, jsonb_array_elements(response->'words') word
  where label = 'dictionary' and word->>'id' in ('jolly','wonderful','swift')),
  array['陽気な','俊敏な','見事な'], 'DB-02 approved Japanese forms');

set local role authenticated;
select pg_temp.as_user(3, false);
select is(api.bootstrap()->>'reason', 'auth_required', 'DB-01 non-anonymous JWT is rejected');
select pg_temp.as_user(1);
insert into samples values ('bootstrap', api.bootstrap());
select is(api.bootstrap()->>'reason', 'ok', 'DB-01 repeated bootstrap succeeds');
select ok(not ((select response from samples where label = 'bootstrap') ?| array['accountId','authUserId']),
  'DB-09 bootstrap keeps internal IDs private');
reset role;

select is((select count(*) from app_private.auth_bindings where auth_user_id = pg_temp.auth_id(1)), 1::bigint,
  'DB-01 bootstrap creates one binding');
select is((select count(*) from app_private.accounts), 1::bigint, 'DB-01 bootstrap reuses account');
select ok(not has_function_privilege('anon','api.bootstrap()','EXECUTE')
  and not has_function_privilege('service_role','api.bootstrap()','EXECUTE')
  and not has_table_privilege('authenticated','app_private.recovery_keys','SELECT'),
  'DB-09 private entrypoints and tables reject client access');

set local role authenticated;
select is(api.preview_name('{"bindingGeneration":1,"version":1,"adjectiveId":"panda","animalId":"panda"}')->>'reason',
  'invalid_input', 'DB-03 wrong category rejected');
select is(api.preview_name('{"bindingGeneration":1,"version":1,"adjectiveId":"free text","animalId":"unknown"}')->>'reason',
  'invalid_input', 'DB-03 unknown words and free text rejected');
select is(api.preview_name('{"bindingGeneration":"1","version":1,"adjectiveId":"jolly","animalId":"panda"}')->>'reason',
  'invalid_input', 'DB-10 a JSON string cannot act as a generation');
select is(api.preview_name('{"bindingGeneration":1,"version":1,"adjectiveId":"jolly","animalId":"panda","accountId":"JollyPanda000"}')->>'reason',
  'invalid_input', 'DB-09 DB-10 undeclared identity is rejected');
select is(api.preview_name('{"bindingGeneration":2,"version":1,"adjectiveId":"jolly","animalId":"panda"}')->>'reason',
  'stale_binding', 'DB-03 DB-09 stale binding cannot generate');
select is(api.preview_name('{"bindingGeneration":1,"version":1,"adjectiveId":"black","animalId":"monkey","roleId":"artist"}')->>'reason',
  'forbidden', 'DB-03 prohibited pair with role');
select is(api.preview_name('{"bindingGeneration":1,"version":1,"adjectiveId":"white","animalId":"monkey"}')->>'reason',
  'forbidden', 'DB-03 prohibited pair without role');
reset role;

-- Internal time and number injection exercise the same transition as the RPC.
insert into samples values ('old', app_private.make_name_candidate(1,1,'jolly','panda',null,0,clock_timestamp()));
insert into samples values ('first', app_private.make_name_candidate(1,1,'jolly','panda',null,0,clock_timestamp()));
select is((select response->>'publicUserId' from samples where label = 'first'), 'JollyPanda000', 'DB-02 no role, number 000');
select is((select response->>'nameJa' from samples where label = 'first'), '陽気なパンダ000', 'DB-02 matching Japanese suffix');

select pg_temp.as_user(2);
set local role authenticated;
select is(api.bootstrap()->>'reason', 'ok', 'DB-01 second anonymous account can bootstrap');
select is(api.register_name(jsonb_build_object('bindingGeneration',1,'confirmed',true,'operationId',gen_random_uuid(),
  'candidateId',(select response->>'candidateId' from samples where label = 'first')))->>'reason',
  'not_found', 'DB-03 other account cannot register a candidate');
reset role;
insert into samples values ('tie', app_private.make_name_candidate(1,1,'jolly','panda',null,0,clock_timestamp()));
select is((select response->>'publicUserId' from samples where label = 'tie'), 'JollyPanda000', 'DB-04 candidate does not reserve number');

select pg_temp.as_user(1);
set local role authenticated;
select is(api.register_name(jsonb_build_object('bindingGeneration',1,'confirmed',true,'operationId',gen_random_uuid(),
  'candidateId',(select response->>'candidateId' from samples where label = 'old')))->>'reason',
  'not_found', 'DB-03 only latest candidate is accepted');
select is(api.register_name(jsonb_build_object('bindingGeneration',1,'confirmed',false,'operationId',gen_random_uuid(),
  'candidateId',(select response->>'candidateId' from samples where label = 'first')))->>'reason',
  'invalid_input', 'DB-03 explicit confirmation is required');
select is(api.register_name(jsonb_build_object('bindingGeneration',1,'confirmed',true,'operationId',gen_random_uuid(),
  'candidateId',(select response->>'candidateId' from samples where label = 'first')))->>'publicUserId',
  'JollyPanda000', 'DB-03 registration uses exact server-generated name');
reset role;

select pg_temp.as_user(2);
set local role authenticated;
select is(api.register_name(jsonb_build_object('bindingGeneration',1,'confirmed',true,'operationId',gen_random_uuid(),
  'candidateId',(select response->>'candidateId' from samples where label = 'tie')))->>'reason',
  'operation_conflict', 'DB-04 collision asks for candidate refresh');
reset role;

select is(app_private.make_name_candidate(1,1,'jolly','panda',null,0,clock_timestamp())->>'publicUserId',
  'JollyPanda001', 'DB-04 refreshing the same words skips the taken number');


insert into samples values ('role', app_private.make_name_candidate(1,1,'swift','fox','artist',999,clock_timestamp()));
select is((select response->>'publicUserId' from samples where label = 'role'), 'SwiftFoxArtist999', 'DB-02 role and number 999');
select is((select response->>'nameJa' from samples where label = 'role'), '俊敏なキツネ芸術家999', 'DB-02 role suffix is shared');
select is(app_private.finish_name_registration(1,(select (response->>'candidateId')::uuid from samples where label = 'role'),
  gen_random_uuid(),(select (response->>'expiresAt')::timestamptz from samples where label = 'role') + interval '1 ms')->>'reason',
  'expired', 'DB-03 candidate expires beyond ten minutes');
select is(app_private.finish_name_registration(1,(select (response->>'candidateId')::uuid from samples where label = 'role'),
  gen_random_uuid(),(select (response->>'expiresAt')::timestamptz from samples where label = 'role'))->>'reason',
  'expired', 'DB-03 candidate expires at ten minutes');
select is(app_private.finish_name_registration(1,(select (response->>'candidateId')::uuid from samples where label = 'role'),
  gen_random_uuid(),(select (response->>'expiresAt')::timestamptz from samples where label = 'role') - interval '1 ms')->>'reason',
  'ok', 'DB-03 candidate is valid immediately before ten minutes');
select is(app_private.finish_name_registration(1,gen_random_uuid(),gen_random_uuid(),clock_timestamp())->>'reason',
  'stale_state', 'DB-04 registration is immutable');

select pg_temp.as_user(4);
set local role authenticated;
select is(api.bootstrap()->>'reason', 'ok', 'DB-01 bootstrap for unregistered recovery issuer');
insert into samples values ('issue-op', jsonb_build_object('bindingGeneration',1,'operationId',gen_random_uuid()));
insert into samples select 'key1', api.issue_recovery(response) from samples where label = 'issue-op';
select ok((select response->>'key' ~ '^1[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]{43}$' from samples where label = 'key1'),
  'DB-05 key has version and Base64url byte lengths');
select ok(not ((select api.issue_recovery(response) from samples where label = 'issue-op') ? 'key'),
  'DB-05 retry does not reveal the original key');
select is(api.issue_recovery(jsonb_build_object('bindingGeneration',1,'operationId',gen_random_uuid()))->>'reason',
  'stale_state', 'DB-05 replacement needs explicit confirmation');
reset role;
select ok((select octet_length(lookup_id) = 16 and octet_length(secret_digest) = 32 and generation = 1
  from app_private.recovery_keys), 'DB-05 stored lookup and digest have expected byte lengths');

select pg_temp.as_user(5);
set local role authenticated;
select is(api.bootstrap()->>'reason', 'ok', 'DB-01 bootstrap for unregistered requester');
select is(api.preview_recovery('{"bindingGeneration":1,"key":"too short"}')->>'reason',
  'invalid_input', 'DB-06 malformed key rejected');
insert into samples select 'challenge1', api.preview_recovery(jsonb_build_object('bindingGeneration',1,'key',response->>'key'))
  from samples where label = 'key1';
select is((select response - array['challengeId','expiresAt'] from samples where label = 'challenge1'),
  '{"reason":"ok","current":{"matches":0},"target":{"matches":0},"hasRecoveryKey":false}'::jsonb,
  'DB-06 preview only reveals comparable statistics and own key status');
reset role;

select pg_temp.as_user(4);
set local role authenticated;
insert into samples values ('key2', api.issue_recovery(jsonb_build_object('bindingGeneration',1,'operationId',gen_random_uuid(),'replaceConfirmed',true)));
select is((select response->>'reason' from samples where label = 'key2'), 'ok', 'DB-05 confirmed reissue succeeds');
reset role;
select is((select generation from app_private.recovery_keys), 2, 'DB-05 reissue advances generation');
select is((select count(*) from app_private.recovery_challenges), 0::bigint, 'DB-05 reissue revokes pending challenge');

select pg_temp.as_user(5);
set local role authenticated;
select is((select api.preview_recovery(jsonb_build_object('bindingGeneration',1,'key',response->>'key'))->>'reason'
  from samples where label = 'key1'), 'not_found', 'DB-05 DB-06 old key returns generic mismatch');
select is((select api.preview_recovery(jsonb_build_object('bindingGeneration',1,'key',response->>'key'))->>'reason'
  from samples where label = 'key2'), 'ok', 'DB-05 DB-06 new key is valid');
select is((select api.preview_recovery(jsonb_build_object('bindingGeneration',1,'key',response->>'key'))->>'reason'
  from samples where label = 'key1'), 'not_found', 'DB-11 failed lookups are normal responses');
select is((select api.preview_recovery(jsonb_build_object('bindingGeneration',1,'key',response->>'key'))->>'reason'
  from samples where label = 'key1'), 'rate_limited', 'DB-11 fifth counted attempt caps further requests');
reset role;
select is((select count(*) from app_private.rate_limits where rate_group = 'recovery_preview' and attempts = 5),
  2::bigint, 'DB-11 failed requests count against both windows');

-- Verify the complete public projection against the approved rows, including connection particles.
select is((select md5(string_agg(concat_ws('|', word->>'category', word->>'id', word->>'word',
  word->>'ja', word->>'connectedJa'), E'\n' order by word->>'category' collate "C", word->>'id' collate "C"))
  from samples, jsonb_array_elements(response->'words') word where label = 'dictionary'),
  '373a4f167bb7c20e584f52c11e4d6d7d', 'DB-02 complete dictionary matches the approved source');
select is((select response->'prohibitedPairs' from samples where label = 'dictionary'),
  '[{"animalId":"monkey","adjectiveId":"black"},{"animalId":"monkey","adjectiveId":"white"}]'::jsonb,
  'DB-02 exact prohibited pairs are public');

select pg_temp.as_user(6);
set local role authenticated;
select is(api.bootstrap()->>'reason', 'ok', 'DB-01 another anonymous caller can bootstrap');
reset role;
insert into app_private.accounts (public_user_id, registered_at)
select 'HappyPanda' || lpad(n::text, 3, '0'), clock_timestamp() from generate_series(0,999) n;
select is(app_private.make_name_candidate(1,1,'happy','panda',null,0,clock_timestamp())->>'reason',
  'full', 'DB-04 all 1000 numbers occupied asks for another combination');
insert into app_private.name_candidates (account_id, auth_user_id, binding_generation, version,
  adjective_id, animal_id, role_id, name_number, expires_at)
select account_id, auth_user_id, generation, 1, 'black', 'monkey', 'artist', 1, clock_timestamp() + interval '10 minutes'
from app_private.auth_bindings where auth_user_id = pg_temp.auth_id(6);
select is(app_private.finish_name_registration(1,(select id from app_private.name_candidates where auth_user_id = pg_temp.auth_id(6)),
  gen_random_uuid(),clock_timestamp())->>'reason', 'forbidden', 'DB-03 saved prohibited pair with role cannot register');
update app_private.name_candidates set adjective_id = 'white', role_id = null where auth_user_id = pg_temp.auth_id(6);
select is(app_private.finish_name_registration(1,(select id from app_private.name_candidates where auth_user_id = pg_temp.auth_id(6)),
  gen_random_uuid(),clock_timestamp())->>'reason', 'forbidden', 'DB-03 saved prohibited pair without role cannot register');

-- Check real RPC throttling and preserve already accepted outcomes at the limit.
select pg_temp.as_user(4);
set local role authenticated;
select is(api.issue_recovery(jsonb_build_object('bindingGeneration',1,'operationId',gen_random_uuid(),'replaceConfirmed',true))->>'reason',
  'rate_limited', 'DB-11 new issue attempts are throttled');
select is((select api.issue_recovery(response)->>'reason' from samples where label = 'issue-op'),
  'ok', 'DB-05 DB-11 accepted retry bypasses throttling');
reset role;

select pg_temp.as_user(6);
update app_private.rate_limits set attempts = 30 where subject_id =
  (select account_id from app_private.auth_bindings where auth_user_id = pg_temp.auth_id(6));
set local role authenticated;
select is(api.preview_name('{"bindingGeneration":1,"version":1,"adjectiveId":"jolly","animalId":"panda"}')->>'reason',
  'rate_limited', 'DB-11 name candidate burst limit applied at RPC');
reset role;
update app_private.rate_limits set window_started_at = clock_timestamp() - interval '1 minute' where rate_group = 'name_candidate';
set local role authenticated;
select is(api.preview_name('{"bindingGeneration":1,"version":1,"adjectiveId":"jolly","animalId":"panda"}')->>'reason',
  'ok', 'DB-11 a new candidate window allows additional generation');
reset role;

select ok((select exists (select from app_private.valid_recovery_challenge(
    c.id,c.auth_user_id,c.current_account_id,c.binding_generation,c.expires_at-interval '1 ms'))
  and not exists (select from app_private.valid_recovery_challenge(
    c.id,c.auth_user_id,c.current_account_id,c.binding_generation,c.expires_at))
  and not exists (select from app_private.valid_recovery_challenge(
    c.id,c.auth_user_id,c.current_account_id,c.binding_generation,c.expires_at+interval '1 ms'))
  and not exists (select from app_private.valid_recovery_challenge(
    c.id,pg_temp.auth_id(6),c.current_account_id,c.binding_generation,c.expires_at-interval '1 ms'))
  from app_private.recovery_challenges c),
  'DB-06 challenge helper checks five-minute boundary and binding owner');

select pg_temp.as_user(1);
set local role authenticated;
insert into samples values ('registered-key', api.issue_recovery(
  jsonb_build_object('bindingGeneration',1,'operationId',gen_random_uuid())));
reset role;

select pg_temp.as_user(6);
set local role authenticated;
insert into samples select 'registered-preview', api.preview_recovery(
  jsonb_build_object('bindingGeneration',1,'key',response->>'key')) from samples where label='registered-key';
select is((select response->'target' from samples where label='registered-preview'),
  '{"matches":0,"rating":1500}'::jsonb,'DB-06 registered target supplies only comparison count and rating');
select is((select api.preview_recovery(jsonb_build_object('bindingGeneration',1,'key',
    left(response->>'key',67) || case right(response->>'key',1) when 'A' then 'E' else 'A' end))->>'reason'
  from samples where label='registered-key'),'not_found','DB-06 incorrect secret and replaced key share a reason');
reset role;

update app_private.rate_limits set attempts=5 where rate_group='recovery_preview'
  and subject_kind='auth' and subject_id=pg_temp.auth_id(6);
set local role authenticated;
select is((select api.preview_recovery(jsonb_build_object('bindingGeneration',1,'key',response->>'key'))->>'reason'
  from samples where label='registered-key'),'rate_limited','DB-11 auth bucket alone throttles preview RPC');
reset role;
update app_private.rate_limits set attempts=1 where rate_group='recovery_preview'
  and subject_kind='auth' and subject_id=pg_temp.auth_id(6);
update app_private.rate_limits set attempts=5 where rate_group='recovery_preview' and subject_kind='account'
  and subject_id=(select account_id from app_private.auth_bindings where auth_user_id=pg_temp.auth_id(6));
set local role authenticated;
select is((select api.preview_recovery(jsonb_build_object('bindingGeneration',1,'key',response->>'key'))->>'reason'
  from samples where label='registered-key'),'rate_limited','DB-11 account bucket alone throttles preview RPC');
reset role;

-- Keep the same subject and account when advancing the fixture binding so
-- only the generation can make an otherwise current candidate ineligible.
insert into auth.users (id, is_anonymous) values (pg_temp.auth_id(7), true);
select pg_temp.as_user(7);
set local role authenticated;
insert into samples values ('generation-bootstrap', api.bootstrap());
insert into samples values ('generation-1-name', api.preview_name(
  '{"bindingGeneration":1,"version":1,"adjectiveId":"sunny","animalId":"cat"}'));
select is((select response->>'reason' from samples where label = 'generation-1-name'),
  'ok', 'DB-03 previous-generation candidate was issued successfully');
reset role;

update app_private.auth_bindings set generation = 2 where auth_user_id = pg_temp.auth_id(7);
set local role authenticated;
select is(api.register_name(jsonb_build_object(
  'bindingGeneration', 2, 'confirmed', true, 'operationId', gen_random_uuid(),
  'candidateId', (select response->>'candidateId' from samples where label = 'generation-1-name')))->>'reason',
  'not_found', 'DB-03 current binding cannot register a candidate issued under its previous generation');
select is((select jsonb_build_array(state->'registered', state->'publicUserId') from (select api.bootstrap() state) profile),
  '[false,null]'::jsonb, 'DB-03 previous-generation candidate leaves the account unregistered with no public ID');

insert into samples values ('generation-2-name', api.preview_name(
  '{"bindingGeneration":2,"version":1,"adjectiveId":"sunny","animalId":"cat"}'));
select is((select response->>'reason' from samples where label = 'generation-2-name'),
  'ok', 'DB-03 current-generation candidate was issued successfully');
select is(api.register_name(jsonb_build_object(
  'bindingGeneration', 1, 'confirmed', true, 'operationId', gen_random_uuid(),
  'candidateId', (select response->>'candidateId' from samples where label = 'generation-2-name')))->>'reason',
  'stale_binding', 'DB-03 previous binding generation cannot register even with a current candidate');
select is((select jsonb_build_array(state->'registered', state->'publicUserId') from (select api.bootstrap() state) profile),
  '[false,null]'::jsonb, 'DB-03 stale binding request leaves the account unregistered with no public ID');
select is((select api.register_name(jsonb_build_object(
  'bindingGeneration', 2, 'confirmed', true, 'operationId', gen_random_uuid(),
  'candidateId', response->>'candidateId'))->>'publicUserId' from samples where label = 'generation-2-name'),
  (select response->>'publicUserId' from samples where label = 'generation-2-name'),
  'DB-03 the same candidate registers with the current binding generation');
reset role;

select * from finish();
rollback;
