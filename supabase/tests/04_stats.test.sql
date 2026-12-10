begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, pg_catalog;
select no_plan();

select is(app_private.elo_delta(1500, opponent, score), delta,
  format('DB-44 approved Elo example vs %s, score %s', opponent, score))
from (values (1100,3,-13,-29), (1300,8,-8,-24), (1500,16,0,-16),
             (1700,24,8,-8), (1900,29,13,-3)) e(opponent, win, draw, loss)
cross join lateral (values (1::numeric,win), (0.5,draw), (0,loss)) s(score,delta);
select is(app_private.round_elo_delta(d), expected, 'DB-44 half values round away from zero')
from (values (12.5::numeric,13),(-12.5,-13)) examples(d,expected);

create function pg_temp.player(n integer) returns uuid language sql immutable
return ('14000000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid;

insert into app_private.accounts (id,public_user_id,registered_at)
values (pg_temp.player(1),'StatsOne',now()), (pg_temp.player(2),'StatsTwo',now());

select is(app_private.current_rating(pg_temp.player(1)), 1500, 'DB-44 initial rating');
select is(app_private.recovery_comparison(pg_temp.player(1)),
  '{"matches":0,"rating":1500}'::jsonb, 'DB-44 initial recovery comparison');
select is(app_private.win_percentage(0,0), null::numeric, 'DB-48 unplayed is unset');
select is(app_private.win_percentage(2,3), 66.7::numeric, 'DB-48 draws count in denominator');

create function pg_temp.settlement(
  mode app_private.match_mode, winner smallint, first_attempt integer, second_attempt integer,
  result_at timestamptz default '2026-11-30 15:00:00+00',
  processed_at timestamptz default '2026-11-30 15:00:01+00'
) returns uuid language plpgsql as $$
declare target uuid;
begin
  target := app_private.start_setup(mode,null,pg_temp.player(1),pg_temp.player(2),result_at,true);
  update app_private.matches set state='finished', ended_at=result_at, expires_at=result_at+interval '30 days',
    winner_slot=winner, end_reason=case when winner is null then 'draw' else 'forfeit' end::app_private.match_end_reason
  where id=target;
  perform app_private.settle_match(target,first_attempt,second_attempt,processed_at);
  return target;
end
$$;

create temporary table sample(label text primary key, id uuid);
insert into sample values ('first',pg_temp.settlement('random',1::smallint,null,null));
select is(app_private.recovery_comparison(pg_temp.player(1)), '{"matches":1,"rating":1516}'::jsonb,
  'DB-44 recovery reads actual random rating and counts');
select is(app_private.current_rating(pg_temp.player(1))+app_private.current_rating(pg_temp.player(2)),3000,
  'DB-44 symmetric deltas preserve sum');
select is((select result_by_slot->'1' from app_private.match_settlements where match_id=(select id from sample where label='first')),
  '{"ratingBefore":1500,"ratingAfter":1516,"ratingDelta":16,"matches":1,"becameOfficial":false,"best":["streak","rating"]}'::jsonb,
  'DB-44 DB-47 DB-48 first win tracks highest Elo and streak but no unsolved record');
select is((select highest_rating from app_private.player_stats where account_id=pg_temp.player(2) and mode='random'),
  1500,'DB-47 a lower Elo keeps the initial high');

insert into sample values
  ('room1',pg_temp.settlement('room',1::smallint,3,null,'2026-11-30 14:59:59+00','2026-11-30 15:00:01+00')),
  ('room2',pg_temp.settlement('room',1::smallint,3,null)),
  ('room3',pg_temp.settlement('room',null,4,4)),
  ('room4',pg_temp.settlement('room',2::smallint,2,null)),
  ('room5',pg_temp.settlement('room',1::smallint,null,null)),
  ('room6',pg_temp.settlement('room',1::smallint,null,null));
select is((select array[matches,wins,losses,draws,current_streak,longest_streak,best_attempts::bigint]
  from app_private.player_stats where account_id=pg_temp.player(1) and mode='room'),
  array[6,4,1,1,2,2,2]::bigint[],'DB-45 DB-47 DB-48 method counts, streak and fewest guesses after forfeiting');
select is(app_private.current_rating(pg_temp.player(1)),1516,'DB-45 room does not change Elo');
select is((select w.wins from app_private.monthly_wins w where account_id=pg_temp.player(1) and mode='room'),
  3::bigint,'DB-45 a late previous-month win does not count in the current JST month');
select is((select result_by_slot->'1'->'best' from app_private.match_settlements join sample on id=match_id where label='room6'),
  '[]'::jsonb,'DB-47 tying longest streak is not a new best');
select is((select result_by_slot->'1'->'best' from app_private.match_settlements join sample on id=match_id where label='room4'),
  '["attempts"]'::jsonb,'DB-48 an earlier solve counts even if the player forfeits');

select app_private.settle_match((select id from sample where label='first'),1,1,'2026-11-30 15:00:10+00');
select is(app_private.recovery_comparison(pg_temp.player(1)), '{"matches":7,"rating":1516}'::jsonb,
  'DB-45 a repeated settlement leaves the original result and totals intact');

insert into sample
select 'unequal-'||n,pg_temp.settlement('random',1::smallint,null,null)
from generate_series(2,5) n;
select is((select result_by_slot->'1'->>'ratingDelta' from app_private.match_settlements
  join sample on id=match_id where label='unequal-2'),'15',
  'DB-44 second match uses unequal starting snapshots');
select is((select result_by_slot->'1'->>'becameOfficial' from app_private.match_settlements
  join sample on id=match_id where label='unequal-5'),'true','DB-44 result delta records the fifth random match');
select is((select result_by_slot->'1'->>'becameOfficial' from app_private.match_settlements
  join sample on id=match_id where label='unequal-4'),'false','DB-44 fourth match stays provisional');
select is(app_private.current_rating(pg_temp.player(1))+app_private.current_rating(pg_temp.player(2)),3000,
  'DB-44 integer rating sum stays constant through unequal rematches');

select is((select result_by_slot->'1'->'best' from app_private.match_settlements join sample on id=match_id where label='room2'),
  '["streak"]'::jsonb,'DB-48 equalling the fewest attempts does not notify');
select is((select result_by_slot->'1'->'best' from app_private.match_settlements join sample on id=match_id where label='room3'),
  '[]'::jsonb,'DB-48 slower solve does not notify');
insert into sample values ('late_after_rollover',
  pg_temp.settlement('room',1::smallint,null,null,'2026-11-30 14:59:59+00','2026-11-30 15:10:00+00'));
select is((select wins from app_private.monthly_wins where account_id=pg_temp.player(1) and mode='room'),
  3::bigint,'DB-45 an already-present current month count survives late previous-month settlement');

insert into app_private.accounts(id,public_user_id,registered_at)
values(pg_temp.player(3),'StatsThree',now()),(pg_temp.player(4),'StatsFour',now());
insert into sample values ('equal_rating_draw',
  app_private.start_setup('random',null,pg_temp.player(3),pg_temp.player(4),'2026-12-01 00:00+00',true));
update app_private.matches set state='finished',end_reason='draw',ended_at='2026-12-01 00:00+00',
  expires_at='2026-12-31 00:00+00' where id=(select id from sample where label='equal_rating_draw');
select app_private.settle_match(id,null,null,'2026-12-01 00:00+00') from sample where label='equal_rating_draw';
select is((select result_by_slot->'1'->'best' from app_private.match_settlements
  join sample on id=match_id where label='equal_rating_draw'),'[]'::jsonb,
  'DB-47 tying highest rating does not notify');

create function pg_temp.non_counting(terminal app_private.match_state, cause app_private.match_end_reason)
returns boolean language plpgsql as $$
declare
  target uuid;
  before_state jsonb;
  before_monthly jsonb;
  result_at timestamptz := '2026-12-01 00:00+00';
begin
  select jsonb_agg(to_jsonb(s) order by account_id,mode) into before_state from app_private.player_stats s;
  select jsonb_agg(to_jsonb(m) order by account_id,mode) into before_monthly from app_private.monthly_wins m;
  target := app_private.start_setup('random',null,pg_temp.player(1),pg_temp.player(2),result_at,true);
  update app_private.matches set state=terminal,end_reason=cause,ended_at=result_at,expires_at=result_at+interval '720 hours'
  where id=target;
  perform app_private.settle_match(target,1,1,result_at);
  return (select jsonb_agg(to_jsonb(s) order by account_id,mode)=before_state from app_private.player_stats s)
    and (select jsonb_agg(to_jsonb(m) order by account_id,mode)=before_monthly from app_private.monthly_wins m)
    and not exists(select from app_private.match_settlements where match_id=target);
end
$$;
select ok(pg_temp.non_counting('not_started','setup_cancelled'),'DB-45 DB-47 unstarted match preserves nonzero statistics');
select ok(pg_temp.non_counting('void','system_failure'),'DB-45 DB-47 void match preserves nonzero statistics');
select * from finish();
rollback;
