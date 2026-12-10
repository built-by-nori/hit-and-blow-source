create table app_private.ranking_versions (
  category text primary key,
  revision uuid not null default gen_random_uuid()
);
insert into app_private.ranking_versions(category) values
  ('official_elo'),('provisional_elo'),('longest_streak'),('monthly_wins');

alter table app_private.ranking_versions enable row level security;
create policy app_rpc_access on app_private.ranking_versions to app_rpc using (true) with check (true);
grant select,update on app_private.ranking_versions to app_rpc;

create function app_private.stats_ranking_value(category text,stats app_private.player_stats) returns bigint
language sql immutable set search_path=''
as $$
  select case
    when stats.mode<>'random' then null
    when category='official_elo' and stats.matches>=5 then stats.rating
    when category='provisional_elo' and stats.matches between 1 and 4 then stats.rating
    when category='longest_streak' and stats.wins>0 then stats.longest_streak
  end
$$;

create function app_private.refresh_stats_rankings() returns trigger
language plpgsql set search_path=''
as $$
declare
  previous app_private.player_stats;
  current_value app_private.player_stats;
begin
  if tg_op<>'INSERT' then previous := old; end if;
  if tg_op<>'DELETE' then current_value := new; end if;
  update app_private.ranking_versions v set revision=gen_random_uuid()
  where (
    app_private.stats_ranking_value(v.category,previous),
    case when v.category in ('official_elo','provisional_elo')
      and app_private.stats_ranking_value(v.category,previous) is not null then previous.matches end
  ) is distinct from (
    app_private.stats_ranking_value(v.category,current_value),
    case when v.category in ('official_elo','provisional_elo')
      and app_private.stats_ranking_value(v.category,current_value) is not null then current_value.matches end
  );
  return null;
end
$$;

create function app_private.refresh_monthly_ranking() returns trigger
language plpgsql set search_path=''
as $$
declare
  this_month date := app_private.jst_month(clock_timestamp());
  previous bigint;
  current_value bigint;
begin
  if tg_op<>'INSERT' and old.mode='random' and old.month_start=this_month then previous := old.wins; end if;
  if tg_op<>'DELETE' and new.mode='random' and new.month_start=this_month then current_value := new.wins; end if;
  if previous is distinct from current_value then
    update app_private.ranking_versions set revision=gen_random_uuid() where category='monthly_wins';
  end if;
  return null;
end
$$;

create trigger refresh_stats_rankings after insert or update or delete on app_private.player_stats
for each row execute function app_private.refresh_stats_rankings();
create trigger refresh_monthly_ranking after insert or update or delete on app_private.monthly_wins
for each row execute function app_private.refresh_monthly_ranking();

create function app_private.ranking_population(requested text,month_key date)
returns table (account_id uuid,public_user_id text,name_ja text,score bigint,matches bigint)
language sql stable set search_path=''
as $$
  select a.id,a.public_user_id,coalesce(a.name_ja,a.public_user_id),value.score,
    case when requested in ('official_elo','provisional_elo') then s.matches end
  from app_private.player_stats s
  join app_private.accounts a on a.id=s.account_id
  left join app_private.monthly_wins w on (w.account_id,w.mode)=(s.account_id,s.mode) and w.month_start=month_key
  cross join lateral (select case when requested='monthly_wins' then w.wins
    else app_private.stats_ranking_value(requested,s) end as score) value
  where s.mode='random' and a.registered_at is not null and value.score is not null
$$;

create function app_private.ranking_page(requested text,cursor_data jsonb,at_time timestamptz) returns jsonb
language plpgsql stable set search_path=''
as $$
declare
  month_key date := app_private.jst_month(at_time);
  current_version text;
  cursor_score bigint;
  cursor_user text;
  page jsonb;
  next_cursor jsonb;
begin
  select revision::text || case when requested='monthly_wins' then ':'||month_key::text else '' end
    into current_version from app_private.ranking_versions where category=requested;
  if not found then return app_private.rpc_result('invalid_input'); end if;
  if cursor_data is not null then
    if not app_private.rpc_payload(cursor_data,384,array['category','version','score','publicUserId'])
      or jsonb_typeof(cursor_data->'category') is distinct from 'string'
      or jsonb_typeof(cursor_data->'version') is distinct from 'string'
      or jsonb_typeof(cursor_data->'score') is distinct from 'number'
      or jsonb_typeof(cursor_data->'publicUserId') is distinct from 'string'
      or (cursor_data->>'score') !~ '^-?[0-9]{1,19}$'
      or octet_length(cursor_data->>'publicUserId') not between 1 and 128 then
      return app_private.rpc_result('invalid_input');
    end if;
    if (cursor_data->>'score')::numeric not between -9223372036854775808::numeric and 9223372036854775807::numeric then
      return app_private.rpc_result('invalid_input');
    end if;
    if cursor_data->>'category'<>requested or cursor_data->>'version'<>current_version then
      return app_private.rpc_result('stale_state');
    end if;
    cursor_score := (cursor_data->>'score')::bigint;
    cursor_user := cursor_data->>'publicUserId';
  end if;

  with ranked as (
    select p.*,rank() over(order by score desc) as rank
    from app_private.ranking_population(requested,month_key) p
  ), page_candidates as (
    select * from ranked
    where rank<=100 and (cursor_user is null or score<cursor_score
      or (score=cursor_score and public_user_id collate "C">cursor_user collate "C"))
    order by score desc,public_user_id collate "C" limit 51
  ), page_rows as (
    select * from page_candidates order by score desc,public_user_id collate "C" limit 50
  )
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
      'publicUserId',r.public_user_id,'nameJa',r.name_ja,'score',r.score,'rank',r.rank,'matches',r.matches))
      order by r.score desc,r.public_user_id collate "C"),'[]'::jsonb),
    case when (select count(*) from page_candidates)>50 then (
      select jsonb_build_object('category',requested,'version',current_version,'score',score,'publicUserId',public_user_id)
      from page_rows order by score,public_user_id collate "C" desc limit 1
    ) end
  into page,next_cursor from page_rows r;

  return app_private.rpc_result('ok') || jsonb_strip_nulls(jsonb_build_object(
    'category',requested,'version',current_version,'rows',page,'nextCursor',next_cursor,
    'month',case when requested='monthly_wins' then month_key end
  ));
end
$$;

create function api.public_rankings(payload jsonb) returns jsonb
language plpgsql stable security definer set search_path=''
as $$
begin
  if not app_private.rpc_payload(payload,512,array['category','cursor'])
    or jsonb_typeof(payload->'category') is distinct from 'string' then
    return app_private.rpc_result('invalid_input');
  end if;
  return app_private.ranking_page(payload->>'category',payload->'cursor',statement_timestamp());
end
$$;

create function app_private.rank_for_actor(actor_id uuid,requested text,month_key date) returns bigint
language sql stable set search_path=''
as $$
  with population as (select * from app_private.ranking_population(requested,month_key))
  select 1+(select count(*) from population higher where higher.score>own.score)
  from population own where own.account_id=actor_id
$$;

create function api.my_rank(payload jsonb) returns jsonb
language plpgsql volatile security definer set search_path=''
as $$
declare
  generation integer := app_private.rpc_generation(payload->'bindingGeneration');
  requested text := payload->>'category';
  actor record;
  this_month date := app_private.jst_month(statement_timestamp());
  own_rank bigint;
  matches bigint;
begin
  perform app_private.no_store();
  if not app_private.rpc_payload(payload,128,array['bindingGeneration','category']) or generation is null
    or jsonb_typeof(payload->'category') is distinct from 'string'
    or not exists (select from app_private.ranking_versions where category=requested) then
    return app_private.rpc_result('invalid_input');
  end if;
  select * into actor from app_private.lock_actor(generation,true);
  if actor.reason<>'ok' then return app_private.rpc_result(actor.reason); end if;
  select app_private.rank_for_actor(actor.account_id,requested,this_month),s.matches into own_rank,matches
  from (values (actor.account_id::uuid)) subject(id)
  left join app_private.player_stats s on s.account_id=subject.id and s.mode='random';
  return app_private.rpc_result('ok') || jsonb_build_object(
    'category',requested,'rank',own_rank,'qualified',own_rank is not null,
    'randomMatches',coalesce(matches,0),'official',coalesce(matches,0)>=5)
    || case when requested='monthly_wins' then jsonb_build_object('month',this_month) else '{}'::jsonb end;
end
$$;

create function app_private.personal_stats(actor_id uuid,requested app_private.match_mode,month_key date) returns jsonb
language sql stable set search_path=''
as $$
  select app_private.actor_name(a.id) || jsonb_build_object(
    'mode',requested,'matches',coalesce(s.matches,0),'wins',coalesce(s.wins,0),
    'losses',coalesce(s.losses,0),'draws',coalesce(s.draws,0),
    'winPercentage',app_private.win_percentage(s.wins,s.matches),
    'currentStreak',coalesce(s.current_streak,0),'longestStreak',coalesce(s.longest_streak,0),
    'bestAttempts',s.best_attempts,'monthlyWins',coalesce(w.wins,0),'month',month_key
  ) || case when requested='random' then jsonb_build_object(
    'rating',coalesce(s.rating,1500),'highestRating',coalesce(s.highest_rating,1500),
    'official',coalesce(s.matches,0)>=5,
    'officialRank',app_private.rank_for_actor(a.id,'official_elo',month_key),
    'provisionalRank',app_private.rank_for_actor(a.id,'provisional_elo',month_key)
  ) else '{}'::jsonb end
  from app_private.accounts a
  left join app_private.player_stats s on s.account_id=a.id and s.mode=requested
  left join app_private.monthly_wins w on (w.account_id,w.mode)=(s.account_id,s.mode) and w.month_start=month_key
  where a.id=actor_id
$$;

create function api.my_stats(payload jsonb) returns jsonb
language plpgsql volatile security definer set search_path=''
as $$
declare
  generation integer := app_private.rpc_generation(payload->'bindingGeneration');
  requested text := payload->>'mode';
  actor record;
begin
  perform app_private.no_store();
  if not app_private.rpc_payload(payload,128,array['bindingGeneration','mode']) or generation is null
    or jsonb_typeof(payload->'mode') is distinct from 'string' or requested not in ('room','random') then
    return app_private.rpc_result('invalid_input');
  end if;
  select * into actor from app_private.lock_actor(generation,true);
  if actor.reason<>'ok' then return app_private.rpc_result(actor.reason); end if;
  return app_private.rpc_result('ok') || app_private.personal_stats(
    actor.account_id,requested::app_private.match_mode,app_private.jst_month(statement_timestamp()));
end
$$;

grant execute on function app_private.stats_ranking_value(text,app_private.player_stats),
  app_private.ranking_population(text,date),app_private.ranking_page(text,jsonb,timestamptz),
  app_private.rank_for_actor(uuid,text,date),app_private.personal_stats(uuid,app_private.match_mode,date) to app_rpc;
grant execute on function api.public_rankings(jsonb) to anon,authenticated;
grant execute on function api.my_rank(jsonb),api.my_stats(jsonb) to authenticated;
grant create on schema api to app_rpc;
alter function api.public_rankings(jsonb) owner to app_rpc;
alter function api.my_rank(jsonb) owner to app_rpc;
alter function api.my_stats(jsonb) owner to app_rpc;
revoke create on schema api from app_rpc;
