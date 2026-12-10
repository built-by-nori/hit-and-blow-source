begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, pg_catalog;
select no_plan();

select has_function('api','public_rankings',array['jsonb'],'DB-49 DB-50 DB-51 paged public rankings');
select has_function('api','my_rank',array['jsonb'],'DB-50 rank outside of publication boundary');
select has_function('api','my_stats',array['jsonb'],'DB-48 DB-51 personal stats');
select has_function('app_private','prune_expired',array['timestamptz'],'DB-53 DB-54 cleanup');

select app_private.lock_admission();
create temporary table accounts(label text primary key,id uuid not null default gen_random_uuid(),auth_id uuid not null default gen_random_uuid());
insert into accounts(label) select unnest(array['None','Room','One','Four','Five','Viewer','Guest']);
insert into accounts(label) select 'JollyPanda'||lpad(i::text,3,'0') from generate_series(1,104) i;
insert into auth.users(id,is_anonymous) select auth_id,true from accounts;
insert into app_private.accounts(id,public_user_id,registered_at)
select id,case when label not in ('Viewer','Guest') then label end,
  case when label not in ('Viewer','Guest') then clock_timestamp() end from accounts;
insert into app_private.auth_bindings(auth_user_id,account_id) select auth_id,id from accounts;
create function pg_temp.viewer(actor text) returns void language sql as $$
  select set_config('request.jwt.claims',jsonb_build_object('sub',auth_id,'role','authenticated','is_anonymous',true)::text,true)
  from accounts where label=actor
$$;
create function pg_temp.rankings(requested text) returns jsonb language sql as $$
  select api.public_rankings(jsonb_build_object('category',requested))
$$;

insert into app_private.player_stats(account_id,mode,matches,wins,losses,draws,longest_streak,rating,highest_rating,best_attempts)
select a.id,'random',record.matches,record.wins,record.losses,0,record.wins,record.rating,1600,3
from accounts a join (values ('One',1,1,0,1540),('Four',4,0,4,1490),('Five',5,2,3,1500))
  record(label,matches,wins,losses,rating) using(label);
insert into app_private.player_stats(account_id,mode,matches,wins,losses,draws,longest_streak,best_attempts)
select id,'room',3,2,0,1,2,4 from accounts where label='Room';
insert into app_private.monthly_wins(account_id,mode,month_start,wins)
select id,'random',app_private.jst_month(clock_timestamp()),1 from accounts where label='One';
select is(pg_temp.rankings('official_elo')#>>'{rows,0,publicUserId}','Five','DB-49 five matches qualify for official Elo');
select results_eq($$select entry->>'publicUserId' from jsonb_array_elements(pg_temp.rankings('provisional_elo')->'rows') entry$$,
  array['One','Four'],'DB-49 one and four matches qualify for provisional Elo');
select results_eq($$select entry->>'publicUserId' from jsonb_array_elements(pg_temp.rankings('longest_streak')->'rows') entry$$,
  array['Five','One'],'DB-49 longest streak only needs a random win');
select results_eq($$select entry->>'publicUserId' from jsonb_array_elements(pg_temp.rankings('monthly_wins')->'rows') entry$$,
  array['One'],'DB-49 monthly rank only needs a random win this month');
select ok(not (pg_temp.rankings('official_elo')#>'{rows,0}' ?| array['highestRating','wins','bestAttempts','winPercentage','accountId']),
  'DB-51 public ranking returns explicit columns');

select pg_temp.viewer('None');
select is(api.my_stats('{"bindingGeneration":1,"mode":"random"}')->'winPercentage','null'::jsonb,'DB-48 no match means no win percentage');
select is(api.my_stats('{"bindingGeneration":1,"mode":"random"}')->>'highestRating','1500','DB-48 initial rating personal projection');
select pg_temp.viewer('Room');
select is(api.my_stats('{"bindingGeneration":1,"mode":"room"}')->>'winPercentage','66.7','DB-48 draw counts in denominator');
select ok(not (api.my_stats('{"bindingGeneration":1,"mode":"room"}') ? 'rating'),'DB-51 room stats have no Elo');
select is(api.my_stats('{"bindingGeneration":1,"mode":"room","publicUserId":"One"}')->>'reason','invalid_input',
  'DB-51 selecting another account is rejected');
select pg_temp.viewer('Guest');
select is(api.my_stats('{"bindingGeneration":1,"mode":"random"}')->>'reason','registration_required','DB-01 unregistered guest cannot get stats');

update app_private.player_stats s set matches=5,losses=5 from accounts a where a.id=s.account_id and a.label='Four';
select ok(pg_temp.rankings('official_elo')->'rows' @> '[{"publicUserId":"Four","matches":5}]' and
  not (pg_temp.rankings('provisional_elo')->'rows' @> '[{"publicUserId":"Four"}]'),
  'DB-49 fourth-to-fifth match moves between populations');
delete from app_private.monthly_wins;
delete from app_private.player_stats;

-- 99 higher scores, a four-person tie at rank 100, and a rank-104 player.
insert into app_private.player_stats(account_id,mode,matches,wins,losses,draws,longest_streak,rating,highest_rating)
select id,'random',5,0,5,0,0,
  case when label<='JollyPanda099' then 1600 else case when label<='JollyPanda103' then 1500 else 1400 end end,1600
from accounts where label like 'JollyPanda%';
create function pg_temp.ranking_pages(requested text) returns table(n integer,response jsonb) language sql stable as $$
  with recursive pages(n,response) as (
    select 1,pg_temp.rankings(requested)
    union all
    select n+1,api.public_rankings(jsonb_build_object('category',requested,'cursor',response->'nextCursor'))
    from pages where response?'nextCursor'
  )
  select * from pages order by n
$$;
create temporary table ranking_pages(n integer primary key,response jsonb);
insert into ranking_pages select * from pg_temp.ranking_pages('official_elo');
select results_eq($$select jsonb_array_length(response->'rows') from ranking_pages order by n$$,
  array[50,50,3],'DB-50 pagination retains all four players tied at rank 100');
select is((select response#>>'{rows,1,publicUserId}' from ranking_pages where n=1),'JollyPanda002',
  'DB-50 tied IDs ordered using C collation');
select is((select response#>>'{rows,0,rank}' from ranking_pages where n=3),'100',
  'DB-50 continuation keeps competition rank across page');
select pg_temp.viewer('JollyPanda104');
select is(api.my_rank('{"bindingGeneration":1,"category":"official_elo"}')->>'rank','104',
  'DB-50 outside publication boundary returns actual rank');
select pg_temp.viewer('Room');
select ok(api.my_rank('{"bindingGeneration":1,"category":"official_elo"}') @> '{"rank":null,"qualified":false}',
  'DB-50 ineligible user has no rank');
select is(api.public_rankings(jsonb_build_object('category','provisional_elo','cursor',response->'nextCursor'))->>'reason',
  'stale_state','DB-51 different category invalidates cursor') from ranking_pages where n=1;
update app_private.player_stats set rating=1500,highest_rating=1600;
select is(api.public_rankings(jsonb_build_object('category','official_elo','cursor',response->'nextCursor'))->>'reason',
  'stale_state','DB-51 population change invalidates cursor') from ranking_pages where n=1;
-- Run the same pagination and eligibility checks for the other populations.
-- These fixtures give 99 higher scores, a four-way tie at 100, and a lower entry.
update app_private.player_stats s set matches=4,wins=f.score,losses=4-f.score,longest_streak=f.score,rating=1300+100*f.score
from (
  select id,case when label<='JollyPanda099' then 3 when label<='JollyPanda103' then 2 else 1 end score
  from accounts where label like 'JollyPanda%'
) f where f.id=s.account_id;
insert into app_private.monthly_wins(account_id,mode,month_start,wins)
select account_id,mode,app_private.jst_month(clock_timestamp()),wins from app_private.player_stats;

create temporary table review_categories(category text primary key);
insert into review_categories values ('provisional_elo'),('longest_streak'),('monthly_wins');
select is((select array_agg(jsonb_array_length(p.response->'rows') order by p.n)
  from pg_temp.ranking_pages(c.category) p),array[50,50,3],
  'DB-50 publish all rank-100 ties across three pages: '||c.category)
from review_categories c order by c.category;
select is((
  select array_agg(r.entry->>'publicUserId' order by p.n,r.ordinal)
  from pg_temp.ranking_pages(c.category) p
  cross join lateral jsonb_array_elements(p.response->'rows') with ordinality r(entry,ordinal)
),array(select 'JollyPanda'||lpad(n::text,3,'0') from generate_series(1,103) n),
  'DB-50 C order with no missing or repeated IDs across pages: '||c.category)
from review_categories c order by c.category;
select is((select response#>>'{rows,0,rank}' from pg_temp.ranking_pages(c.category) where n=3),'100',
  'DB-50 rank is preserved after pagination: '||c.category)
from review_categories c order by c.category;

create function pg_temp.rank_as(label text,category text) returns jsonb language plpgsql as $$
begin
  perform pg_temp.viewer(label);
  return api.my_rank(jsonb_build_object('bindingGeneration',1,'category',category));
end
$$;
select ok(pg_temp.rank_as('JollyPanda104',category) @> '{"reason":"ok","rank":104,"qualified":true}'
  and pg_temp.rank_as('Room',category) @> '{"reason":"ok","rank":null,"qualified":false}',
  'DB-50 outside rank and ineligibility are distinct: '||category)
from review_categories order by category;

delete from app_private.monthly_wins where account_id in (
  select id from accounts where label in ('JollyPanda102','JollyPanda103','JollyPanda104'));
delete from app_private.player_stats where account_id in (
  select id from accounts where label in ('JollyPanda102','JollyPanda103','JollyPanda104'));
update app_private.monthly_wins set wins=1;
update app_private.player_stats set wins=1,losses=3,longest_streak=1,rating=1500;
select ok((select array_agg(jsonb_array_length(p.response->'rows') order by p.n)
    from pg_temp.ranking_pages(c.category) p)=array[50,50,1]
  and not exists (
    select from pg_temp.ranking_pages(c.category) p cross join lateral jsonb_array_elements(p.response->'rows') entry
    where entry->>'rank'<>'1'
  ),'DB-50 all 101 tied entrants share first place: '||c.category)
from review_categories c order by c.category;
delete from app_private.monthly_wins;
update app_private.player_stats set matches=5,wins=0,losses=5,longest_streak=0;

truncate ranking_pages;
insert into ranking_pages select * from pg_temp.ranking_pages('official_elo');
select is((select sum(jsonb_array_length(response->'rows')) from ranking_pages),101::bigint,'DB-50 all 101 tied players are published');
select is((select response#>>'{rows,0,rank}' from ranking_pages where n=3),'1','DB-50 101st entry is tied for first');

-- Competition ranks depend only on score, independently of the tie-break
-- order used to display or paginate participants.
update app_private.player_stats s set rating=case a.label
  when 'JollyPanda001' then 9 when 'JollyPanda002' then 9 when 'JollyPanda003' then 8
  when 'JollyPanda004' then 7 when 'JollyPanda005' then 7 when 'JollyPanda006' then 6 else 0 end
from accounts a where a.id=s.account_id;
select results_eq($$select (entry->>'rank')::integer
  from jsonb_array_elements(pg_temp.rankings('official_elo')->'rows') entry where (entry->>'score')::integer>0$$,
  array[1,1,3,4,4,6],'DB-50 competition ranking skips ranks occupied by a tie');
update app_private.player_stats s set rating=1500-right(a.label,3)::integer
from accounts a where a.id=s.account_id;
select is(app_private.rank_for_actor((select id from accounts where label='JollyPanda101'),'official_elo',
  app_private.jst_month(clock_timestamp())),101::bigint,'DB-50 exactly 100 higher scores gives rank 101');
select ok(not (pg_temp.rankings('official_elo')->'rows' @> '[{"publicUserId":"JollyPanda101"}]')
  and not (app_private.ranking_page('official_elo',pg_temp.rankings('official_elo')->'nextCursor',clock_timestamp()) ? 'nextCursor'),
  'DB-50 publish only first 100 when no boundary tie');

insert into app_private.monthly_wins(account_id,mode,month_start,wins)
select account_id,'random','2026-11-01',1 from app_private.player_stats;
select is(app_private.ranking_page('monthly_wins',
  app_private.ranking_page('monthly_wins',null,'2026-11-30 14:59:59.999+00')->'nextCursor',
  '2026-11-30 15:00+00')->>'reason','stale_state','DB-51 JST month boundary invalidates prior-month cursor');
select is(app_private.jst_month('2026-11-30 14:59:59.999+00'),'2026-11-01'::date,'DB-52 JST immediately before boundary');
select is(app_private.jst_month('2026-11-30 15:00+00'),'2026-12-01'::date,'DB-52 JST at boundary');
select is(app_private.jst_month('2026-11-30 15:00:00.001+00'),'2026-12-01'::date,'DB-52 JST immediately after boundary');

create temporary table retention(label text primary key,match_id uuid);
insert into retention
select fixtures.label,app_private.start_setup('room',null,one.id,five.id,clock_timestamp()-offset_time,true)
from accounts one,accounts five,(values ('old',interval '721 hours'),('retained',interval '719 hours'),
  ('active',interval '10 seconds')) fixtures(label,offset_time)
where one.label='One' and five.label='Five';
select app_private.finish_match(r.match_id,'setup_cancelled',null,m.phase_started_at,m.phase_started_at)
from retention r join app_private.matches m on m.id=r.match_id where r.label<>'active';
insert into app_private.result_audience(match_id,account_id,admitted_at)
select match_id,a.id,m.ended_at from retention r join app_private.matches m on m.id=r.match_id
cross join accounts a where r.label<>'active' and a.label='Viewer';
insert into app_private.match_secrets(match_id,player_slot,digits)
select match_id,1,'012' from retention where label<>'active';
select ok(app_private.match_result_view(a.id,r.match_id,m.expires_at-interval '1 millisecond',false) is not null
  and app_private.match_result_view(a.id,r.match_id,m.expires_at,false) is null
  and app_private.match_result_view(a.id,r.match_id,m.expires_at+interval '1 millisecond',false) is null,
  'DB-53 both ACL roles lose access at exactly 720 hours')
from retention r join app_private.matches m on m.id=r.match_id
cross join accounts a where r.label='old' and a.label in ('One','Viewer');
-- A real settlement changes the public population and leaves its original
-- result delta in place when the player's cumulative rating changes later.
insert into retention
select 'ranking_win',app_private.start_setup('random',null,one.id,five.id,clock_timestamp()-interval '10 seconds',true)
from accounts one,accounts five where one.label='One' and five.label='Five';
select app_private.finish_match(match_id,'forfeit',1::smallint,clock_timestamp()-interval '1 second',clock_timestamp())
from retention where label='ranking_win';
select ok(pg_temp.rankings('provisional_elo')->'rows' @> '[{"publicUserId":"One","score":1516,"matches":1}]',
  'DB-45 settlement updates the public Elo population');
select pg_temp.viewer('One');
select is(api.get_result(jsonb_build_object('bindingGeneration',1,'matchId',r.match_id))#>>'{settlement,ratingDelta}','16',
  'DB-49 result contains confirmed old Elo delta') from retention r where label='ranking_win';
update app_private.player_stats set rating=1520,highest_rating=1520 where account_id=(select id from accounts where label='One');
select is(api.get_result(jsonb_build_object('bindingGeneration',1,'matchId',r.match_id))#>>'{settlement,ratingAfter}','1516',
  'DB-49 reloading the result preserves the match-time rating') from retention r where label='ranking_win';

insert into app_private.command_receipts(account_id,operation_id,auth_user_id,binding_generation,operation_kind,
  match_id,accepted_at,admission_generation)
select a.id,gen_random_uuid(),a.auth_id,1,'fixture',r.match_id,clock_timestamp(),null
from accounts a cross join retention r where a.label='One' and r.label in ('old','retained');
insert into app_private.command_receipts(account_id,operation_id,auth_user_id,binding_generation,operation_kind,
  accepted_at,admission_generation)
select a.id,gen_random_uuid(),a.auth_id,1,'join_random',
  clock_timestamp()-case when a.label='One' then interval '24 hours 1 second' else interval '23 hours' end,1
from accounts a where a.label in ('One','Five');
insert into app_private.name_candidates(account_id,auth_user_id,binding_generation,version,adjective_id,animal_id,name_number,expires_at)
select a.id,a.auth_id,1,1,'jolly','panda',7,
  clock_timestamp()+case when a.label='Guest' then interval '-1 second' else interval '1 day' end
from accounts a where a.label in ('Guest','Viewer');
insert into app_private.recovery_keys(account_id,lookup_id,secret_digest,generation)
select id,app_private.secure_bytes(16),app_private.sha256(app_private.secure_bytes(32)),1 from accounts where label='One';
insert into app_private.recovery_challenges(auth_user_id,binding_generation,current_account_id,target_account_id,key_generation,expires_at)
select a.auth_id,1,a.id,target.id,1,
  clock_timestamp()+case when a.label='Guest' then interval '-1 second' else interval '5 minutes' end
from accounts a cross join accounts target where a.label in ('Guest','Viewer') and target.label='One';
insert into app_private.rate_limits
select 'account',id,'admission',clock_timestamp()-case when label='Guest' then interval '1 minute' else interval '30 seconds' end,1
from accounts where label in ('Guest','Viewer');
insert into app_private.rooms(host_account_id,code,wait_expires_at,current_match_id,closed_at)
select a.id,'ZXY234',clock_timestamp()-interval '25 hours',r.match_id,clock_timestamp()-interval '24 hours'
from accounts a cross join retention r where a.label='Room' and r.label='retained';
update app_private.matches m set room_id=r.id
from app_private.rooms r where r.code='ZXY234' and m.id=r.current_match_id;
update app_private.accounts set last_random_opponent_id=(select id from accounts where label='Five')
where id=(select id from accounts where label='One');
create temporary table preserved as
select (select jsonb_agg(to_jsonb(s) order by s.account_id,s.mode) from app_private.player_stats s) stats,
  (select jsonb_agg(to_jsonb(w) order by w.account_id,w.mode)
    from app_private.monthly_wins w where month_start=app_private.jst_month(clock_timestamp())) as monthly_rows,
  (select last_random_opponent_id from app_private.accounts where id=(select id from accounts where label='One')) opponent;

select app_private.prune_expired(clock_timestamp());
select ok(not exists (select from app_private.matches where id=r.match_id)
  and not exists (select from app_private.match_secrets where match_id=r.match_id)
  and not exists (select from app_private.result_audience where match_id=r.match_id),
  'DB-53 expired details, secret, and result ACL are deleted') from retention r where r.label='old';
select is((select count(*) from app_private.matches m join retention r on r.match_id=m.id),3::bigint,
  'DB-53 active and retained matches remain');
select ok(stats=(select jsonb_agg(to_jsonb(s) order by s.account_id,s.mode) from app_private.player_stats s)
  and monthly_rows=(select jsonb_agg(to_jsonb(w) order by w.account_id,w.mode) from app_private.monthly_wins w)
  and opponent=(select last_random_opponent_id from app_private.accounts where id=(select id from accounts where label='One')),
  'DB-53 cleanup leaves total stats, Elo, bests, current month and prior opponent unchanged') from preserved;
select ok(not exists(select from app_private.rooms where code='ZXY234')
  and exists (select from app_private.matches m join retention r on r.match_id=m.id where r.label='retained'),
  'DB-54 closed room deletion preserves still-retained match');
select is((select count(*) from app_private.command_receipts),2::bigint,'DB-53 DB-54 retain current receipts and delete expired match and admission receipts');
select is((select count(*) from app_private.name_candidates),1::bigint,'DB-54 expired name candidate removed');
select is((select count(*) from app_private.recovery_challenges),1::bigint,'DB-54 expired recovery challenge removed');
select is((select count(*) from app_private.recovery_keys),1::bigint,'DB-54 active key retained');
select is((select count(*) from app_private.rate_limits),1::bigint,'DB-54 expired bucket removed');
select is((select count(*) from app_private.monthly_wins where month_start<app_private.jst_month(clock_timestamp())),0::bigint,
  'DB-54 expired month rows are deleted');

create function pg_temp.settle_at(required_mode app_private.match_mode,cause app_private.match_end_reason,
  result_at timestamptz,confirmed_at timestamptz) returns void
language plpgsql as $$
declare
  first_id uuid := (select id from accounts where label='One');
  second_id uuid := (select id from accounts where label='Five');
  target uuid;
begin
  target := app_private.start_setup(required_mode,null,first_id,second_id,result_at-interval '1 minute',true);
  perform app_private.finish_match(target,cause,1::smallint,result_at,confirmed_at);
end
$$;

insert into app_private.monthly_wins(account_id,mode,month_start,wins)
select id,'random','2026-12-01',7 from accounts where label='One'
on conflict (account_id,mode) do update set month_start=excluded.month_start,wins=excluded.wins;
select pg_temp.settle_at('random','forfeit','2026-11-30 14:59:59.999+00','2026-12-01 00:00+00');
select pg_temp.settle_at('random','turn_timeout','2026-11-30 14:59:59.999+00','2026-12-01 00:00+00');
select is(app_private.ranking_page('monthly_wins',null,'2026-12-01 00:00+00')#>>'{rows,0,score}','7',
  'DB-52 late operation and late timeout from previous JST month keep December wins');
select pg_temp.settle_at('random','forfeit','2026-11-30 15:00+00','2026-11-30 15:00:01+00');
select pg_temp.settle_at('random','turn_timeout','2026-11-30 15:00:00.001+00','2026-11-30 15:00:01+00');
select pg_temp.settle_at('room','forfeit','2026-11-30 15:00:00.001+00','2026-11-30 15:00:01+00');
select is(app_private.ranking_page('monthly_wins',null,'2026-12-01 00:00+00')#>>'{rows,0,score}','9',
  'DB-52 only current-month random results add to the public count, including the exact boundary');

select * from finish();
rollback;
