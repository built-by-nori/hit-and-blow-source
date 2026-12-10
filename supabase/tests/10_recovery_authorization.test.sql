begin;
create extension if not exists pgtap with schema extensions;
set local search_path=extensions,pg_catalog;
select no_plan();

select has_function('api','confirm_recovery',array['jsonb'],'DB-06 DB-07 DB-08 atomic binding switch');
select has_function('api','recovery_status',array['jsonb'],'DB-07 success recovery after response loss');

select app_private.lock_admission();
create temporary table subjects(label text primary key,account_id uuid default gen_random_uuid(),auth_id uuid default gen_random_uuid());
insert into subjects(label) select unnest(array['fresh','with_key','target','peer','wait','setup','playing','spectating','other','fail','expired','before_limit','at_limit','after_limit','revoked']);
insert into auth.users(id,is_anonymous) select auth_id,true from subjects;
insert into app_private.accounts(id,public_user_id,registered_at)
select account_id,case when label<>'fresh' then 'Restore'||label end,
  case when label<>'fresh' then clock_timestamp() end from subjects;
insert into app_private.auth_bindings(auth_user_id,account_id) select auth_id,account_id from subjects;
create temp table other_bindings(label text primary key,auth_id uuid default gen_random_uuid());
insert into other_bindings(label) values('with_key'),('target');
insert into auth.users(id,is_anonymous) select auth_id,true from other_bindings;
insert into app_private.auth_bindings(auth_user_id,account_id)
select x.auth_id,s.account_id from other_bindings x join subjects s using(label);
insert into app_private.recovery_keys(account_id,lookup_id,secret_digest,generation)
select account_id,app_private.secure_bytes(16),app_private.sha256(app_private.secure_bytes(32)),1
from subjects where label in ('with_key','target');

create function pg_temp.as_subject(selected text) returns void language sql as $$
  select set_config('request.jwt.claims',jsonb_build_object('sub',auth_id,'role','authenticated','is_anonymous',true)::text,true)
  from subjects where label=selected
$$;
create function pg_temp.account(selected text) returns uuid language sql as $$
  select account_id from subjects where label=selected
$$;
create temporary table challenges(label text primary key,id uuid,operation_id uuid default gen_random_uuid());
with made as (
  insert into app_private.recovery_challenges(auth_user_id,binding_generation,current_account_id,target_account_id,key_generation,expires_at)
  select auth_id,1,account_id,pg_temp.account('target'),1,clock_timestamp()+
    case when label='expired' then interval '-1 millisecond' else interval '5 minutes' end
  from subjects where label<>'target' returning id,auth_user_id
)
insert into challenges(label,id) select s.label,m.id from made m join subjects s on s.auth_id=m.auth_user_id;
create function pg_temp.request(selected text,loss_confirmed boolean default true) returns jsonb language sql as $$
  select jsonb_build_object('bindingGeneration',1,'operationId',operation_id,'challengeId',id,
    'switchConfirmed',true,'lossConfirmed',loss_confirmed) from challenges where label=selected
$$;

select pg_temp.as_subject('fresh');
select is(api.confirm_recovery(pg_temp.request('fresh',false))->>'reason','invalid_input','DB-07 separate loss confirmation required without source key');
select is(api.confirm_recovery(pg_temp.request('fresh')-'switchConfirmed')->>'reason','invalid_input','DB-07 explicit switch confirmation required');
select is(api.confirm_recovery(pg_temp.request('fresh')||'{"lossConfirmed":"true"}')->>'reason','invalid_input','DB-10 confirmations must be boolean');
select is(api.confirm_recovery(pg_temp.request('fresh')||'{"observedAt":"2026-12-06T12:00:00Z"}')->>'reason',
  'invalid_input','DB-10 caller cannot supply acceptance time');

select pg_temp.as_subject('other');
select is(api.confirm_recovery(pg_temp.request('fresh'))->>'reason','not_found','DB-06 third-party binding cannot consume challenge');
select pg_temp.as_subject('expired');
select is(api.confirm_recovery(pg_temp.request('expired'))->>'reason','not_found','DB-06 expired challenge is rejected');

create temporary table games(label text primary key,match_id uuid);
insert into games values ('target',app_private.start_setup('random',null,pg_temp.account('target'),pg_temp.account('peer'),clock_timestamp(),true));
insert into app_private.active_participations(account_id,role,match_id,joined_at)
select account_id,'player',match_id,clock_timestamp()
from games cross join subjects where games.label='target' and subjects.label in ('target','peer');
insert into app_private.player_stats(account_id,mode,matches,wins,losses,draws,longest_streak,rating,highest_rating)
values (pg_temp.account('target'),'random',3,2,0,1,2,1532,1532),
  (pg_temp.account('with_key'),'random',1,0,1,0,0,1484,1500);
insert into games values ('setup',app_private.start_setup('room',null,pg_temp.account('setup'),pg_temp.account('other'),clock_timestamp(),true));
insert into games values ('playing',app_private.start_setup('room',null,pg_temp.account('playing'),pg_temp.account('other'),clock_timestamp(),true));
update app_private.matches m set state='playing',turn_no=1,turn_slot=1,started_at=phase_started_at
from games g where m.id=g.match_id and g.label='playing';
insert into app_private.active_participations(account_id,role,match_id,joined_at)
select pg_temp.account(label),'player',match_id,clock_timestamp() from games where label in ('setup','playing');
insert into app_private.active_participations(account_id,role,match_id,joined_at)
select pg_temp.account('spectating'),'spectator',match_id,clock_timestamp() from games where label='target';
select app_private.acquire_participation(pg_temp.account('wait'),'player',
  (app_private.create_wait_room(pg_temp.account('wait'),clock_timestamp())).id,null,null,clock_timestamp());

create function pg_temp.attempt(selected text) returns text language plpgsql as $$
begin
  perform pg_temp.as_subject(selected);
  return api.confirm_recovery(pg_temp.request(selected))->>'reason';
end
$$;
select results_eq($$select pg_temp.attempt(label) from (values ('wait'),('setup'),('playing'),('spectating')) stages(label)$$,
  array['stale_state','stale_state','stale_state','stale_state'],'DB-08 source active in all four stages blocks recovery');
select is((select count(*) from app_private.recovery_challenges where consumed_at is not null),0::bigint,
  'DB-08 participation guard refusal does not consume challenges');

-- Leave a room offer for the source to close on a successful switch.
insert into games values ('old',app_private.start_setup('room',null,pg_temp.account('with_key'),pg_temp.account('other'),
  clock_timestamp()-interval '2 seconds',true));
select app_private.finish_match(match_id,'setup_cancelled',null,clock_timestamp()-interval '1 second',clock_timestamp())
from games where label='old';
insert into app_private.rematch_offers(match_id,deadline_at)
select match_id,clock_timestamp()+interval '5 minutes' from games where label='old';

-- The switching account also has a live continuation intent as a spectator in a different room.
create temporary table old_watch as
select r.id as room_id,r.code,gen_random_uuid() as connection_id
from app_private.create_wait_room(pg_temp.account('other'),clock_timestamp()) r;
insert into games
select 'old_watch',app_private.start_setup('room',room_id,pg_temp.account('other'),pg_temp.account('fail'),clock_timestamp(),true)
from old_watch;
select pg_temp.as_subject('with_key');
select is(api.join_spectator(jsonb_build_object('bindingGeneration',1,'participationGeneration',
  (select participation_generation from app_private.accounts where id=pg_temp.account('with_key')),
  'operationId',gen_random_uuid(),'code',code,'connectionId',connection_id))->>'reason',
  'ok','DB-07 switching account joins another room as spectator') from old_watch;
select app_private.finish_match(match_id,'setup_cancelled',null,clock_timestamp(),clock_timestamp())
from games where label='old_watch';
select is(api.set_watch_continuation(jsonb_build_object('bindingGeneration',1,'operationId',gen_random_uuid(),
  'matchId',g.match_id,'connectionId',w.connection_id,'wants',true))#>>'{rematch,watchWants}',
  'true','DB-07 switching account has a live spectator continuation intent')
from games g cross join old_watch w where g.label='old_watch';

create temporary table preserved_accounts as
select to_jsonb(a) as profile,to_jsonb(s) as stats,a.id as account_id
from app_private.accounts a join app_private.player_stats s on s.account_id=a.id
where a.id in (pg_temp.account('with_key'),pg_temp.account('target'));

select pg_temp.as_subject('with_key');
create temporary table old_topic as
  select 'binding:'||b.topic_id as value from app_private.auth_bindings b
  join subjects s on s.auth_id=b.auth_user_id where s.label='with_key';
create temporary table restore_result as select api.confirm_recovery(pg_temp.request('with_key',false)) response;
select ok(response @> '{"reason":"ok","restored":true,"bindingGeneration":2,"publicUserId":"Restoretarget"}'
  and response#>>'{participation,state}'='setup' and response ? 'subscriptionTopic',
  'DB-07 successful switch returns target active participation and new topic') from restore_result;
select ok(not app_private.can_subscribe(value)
  and app_private.can_subscribe((select response->>'subscriptionTopic' from restore_result)),
  'DB-39 new generation invalidates the old topic') from old_topic;
select ok((select status from app_private.rematch_offers where match_id=(select match_id from games where label='old'))='closed',
  'DB-07 source old rematch is closed');
select ok((select b.account_id=pg_temp.account('with_key') and b.generation=1 from app_private.auth_bindings b
    join other_bindings o on o.auth_id=b.auth_user_id where o.label='with_key')
  and (select b.account_id=pg_temp.account('target') and b.generation=1 from app_private.auth_bindings b
    join other_bindings o on o.auth_id=b.auth_user_id where o.label='target'),
  'DB-07 other devices retain their own binding');
select ok(not exists (select from app_private.rematch_watch w where w.account_id=pg_temp.account('with_key'))
  and exists (select from app_private.rematch_offers o join games g on g.match_id=o.match_id
    where g.label='old_watch' and o.status='open'),
  'DB-07 switch removes source watch intent without closing the other players’ offer');
select is(api.get_result(jsonb_build_object('bindingGeneration',2,'matchId',match_id))->>'reason','forbidden',
  'DB-07 switched binding now uses target ACL') from games where label='old_watch';
do $$
begin
  perform set_config('request.jwt.claims',jsonb_build_object(
    'sub',auth_id,'role','authenticated','is_anonymous',true)::text,true)
  from other_bindings where label='with_key';
end
$$;
select is(api.get_result(jsonb_build_object('bindingGeneration',1,'matchId',match_id))->>'state','not_started',
  'DB-07 source other device retains result ACL after watcher intent is closed') from games where label='old_watch';
select ok((select count(*) from preserved_accounts)=2 and not exists (
  select from preserved_accounts b
  left join app_private.accounts a on a.id=b.account_id
  left join app_private.player_stats c on c.account_id=b.account_id and c.mode='random'
  where b.profile is distinct from to_jsonb(a) or b.stats is distinct from to_jsonb(c)
), 'DB-07 both accounts retain their profiles and complete stats');
select pg_temp.as_subject('with_key');
select is((select consumed_at is not null from app_private.recovery_challenges where id=(select id from challenges where label='with_key')),
  true,'DB-06 successful confirmation consumes the challenge atomically');
select is(api.confirm_recovery(pg_temp.request('with_key',false)),'{"reason":"ok","restored":true,"bindingGeneration":2}'::jsonb,
  'DB-07 duplicate request reports successful switch without profile or secrets');
select is(api.recovery_status(pg_temp.request('with_key',false)-'bindingGeneration'-'challengeId'-'lossConfirmed'-'switchConfirmed'),
  '{"reason":"ok","restored":true,"bindingGeneration":2}'::jsonb,'DB-07 status accepts only original operation ID');
select is(api.confirm_recovery(pg_temp.request('with_key',false)||jsonb_build_object('operationId',gen_random_uuid()))->>'reason',
  'stale_binding','DB-06 consumed old challenge cannot be resubmitted with another operation');
select is(api.get_participation('{"bindingGeneration":1}')->>'reason','stale_binding','DB-08 old binding cannot fetch active state');
select is(api.join_random(jsonb_build_object('bindingGeneration',1,'participationGeneration',1,'operationId',gen_random_uuid()))->>'reason',
  'stale_binding','DB-08 old binding cannot take a slot');
select pg_temp.as_subject('other');
select is(api.recovery_status(jsonb_build_object('operationId',operation_id))->>'reason','not_found',
  'DB-07 another binding cannot see the receipt') from challenges where label='with_key';

select pg_temp.as_subject('fresh');
select is(api.confirm_recovery(pg_temp.request('fresh'))->>'reason','ok','DB-01 DB-07 unregistered source may switch with both confirmations');
select pg_temp.as_subject('wait');
select app_private.end_wait(room_id,'room','cancelled',clock_timestamp()) from app_private.active_participations
where account_id=pg_temp.account('wait');
select is(api.confirm_recovery(pg_temp.request('wait'))->>'reason','ok','DB-08 source can retry after releasing wait slot');

create function pg_temp.refuse_receipt() returns trigger language plpgsql as $$
begin
  raise exception 'synthetic receipt failure';
end
$$;
create trigger refuse_receipt before insert on app_private.recovery_receipts for each row execute function pg_temp.refuse_receipt();
select pg_temp.as_subject('fail');
select is(api.confirm_recovery(pg_temp.request('fail'))->>'reason','internal_error','DB-07 receipt failure returns stable reason');
select ok((select generation=1 and account_id=pg_temp.account('fail') from app_private.auth_bindings
    where auth_user_id=(select auth_id from subjects where label='fail'))
  and (select consumed_at is null from app_private.recovery_challenges where id=(select id from challenges where label='fail')),
  'DB-07 receipt failure rolls back binding and challenge');
drop trigger refuse_receipt on app_private.recovery_receipts;

create function pg_temp.confirm_at(selected text,difference interval) returns text
language plpgsql as $$
declare
  fixture record;
begin
  perform pg_temp.as_subject(selected);
  select c.id,c.operation_id,r.expires_at into fixture
  from challenges c join app_private.recovery_challenges r using(id) where c.label=selected;
  return app_private.recovery_confirmation(1,fixture.operation_id,fixture.id,true,fixture.expires_at+difference)->>'reason';
end
$$;
select is(pg_temp.confirm_at('before_limit',interval '-1 millisecond'),'ok','DB-06 confirmation accepted 1 ms before expiry');
select is(pg_temp.confirm_at('at_limit',interval '0'),'not_found','DB-06 confirmation refused at expiry');
select is(pg_temp.confirm_at('after_limit',interval '1 millisecond'),'not_found','DB-06 confirmation refused 1 ms after expiry');

select pg_temp.as_subject('target');
select is(api.issue_recovery(jsonb_build_object('bindingGeneration',1,'operationId',gen_random_uuid(),'replaceConfirmed',true))->>'reason',
  'ok','DB-06 target can rotate the recovery key');
select pg_temp.as_subject('revoked');
select is(api.confirm_recovery(pg_temp.request('revoked'))->>'reason','not_found','DB-06 reissued key revokes pending confirmation');

create function pg_temp.invalid_public_payload() returns setof text language plpgsql as $$
declare
  entry record;
  response jsonb;
begin
  for entry in select p.proname from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='api' and p.pronargs=1 and p.proargtypes[0]='jsonb'::regtype
  loop
    execute format('select api.%I($1)',entry.proname) into response
      using '{"acceptedAt":"2026-12-06T00:00:00Z","winnerSlot":1,"accountId":"someone-else"}'::jsonb;
    if response is distinct from '{"reason":"invalid_input"}'::jsonb then
      return next entry.proname::text;
    end if;
  end loop;
end
$$;
select is_empty('select pg_temp.invalid_public_payload()',
  'DB-10 every JSON RPC rejects caller-supplied identity, time and result fields with a stable reason');

select ok(not exists (
  select from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='api' and (
    not p.prosecdef or not ('search_path=""'=any(p.proconfig)) or
    pg_get_userbyid(p.proowner)<>case when p.proname='api_probe' then 'app_probe' else 'app_rpc' end or
    has_function_privilege('anon',p.oid,'EXECUTE') is distinct from
      (p.proname in ('public_live_matches','public_rankings','name_dictionary','api_probe')) or
    has_function_privilege('authenticated',p.oid,'EXECUTE') is distinct from (p.proname<>'api_probe')
  )
), 'DB-09 all API functions have expected owner, empty search_path and explicit role access');
select ok(not exists (
  select from pg_class c join pg_namespace n on n.oid=c.relnamespace
  where n.nspname='app_private' and c.relkind='r' and
    (not c.relrowsecurity or has_table_privilege('authenticated',c.oid,'SELECT,INSERT,UPDATE,DELETE')
      or has_table_privilege('anon',c.oid,'SELECT,INSERT,UPDATE,DELETE'))
),'DB-09 no client table read or write access and private tables use RLS');
select ok(not has_function_privilege('authenticated','app_private.prune_expired(timestamptz)','EXECUTE')
  and not has_function_privilege('authenticated','app_private.set_admission_limit(integer)','EXECUTE')
  and not has_schema_privilege('authenticated','app_private','USAGE'),'DB-09 private operations are not client RPCs');

select * from finish();
rollback;
