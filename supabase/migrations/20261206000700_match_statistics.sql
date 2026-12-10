create table app_private.player_stats (
  account_id uuid not null references app_private.accounts(id),
  mode app_private.match_mode not null,
  matches bigint not null default 0,
  wins bigint not null default 0 check (wins >= 0),
  losses bigint not null default 0 check (losses >= 0),
  draws bigint not null default 0 check (draws >= 0),
  current_streak bigint not null default 0 check (current_streak >= 0),
  longest_streak bigint not null default 0 check (longest_streak between current_streak and wins),
  best_attempts integer check (best_attempts > 0),
  rating integer,
  highest_rating integer check (highest_rating >= greatest(rating, 1500)),
  primary key (account_id, mode),
  check (matches = wins + losses + draws),
  check (num_nonnulls(rating, highest_rating) = case mode when 'random' then 2 else 0 end)
);

create table app_private.monthly_wins (
  account_id uuid not null,
  mode app_private.match_mode not null,
  month_start date not null check (extract(day from month_start) = 1),
  wins bigint not null check (wins > 0),
  primary key (account_id, mode),
  foreign key (account_id, mode) references app_private.player_stats (account_id, mode)
);

create table app_private.match_settlements (
  match_id uuid primary key references app_private.matches(id) on delete cascade,
  result_by_slot jsonb not null
);

alter table app_private.player_stats enable row level security;
alter table app_private.monthly_wins enable row level security;
alter table app_private.match_settlements enable row level security;
create policy app_rpc_access on app_private.player_stats to app_rpc using (true) with check (true);
create policy app_rpc_access on app_private.monthly_wins to app_rpc using (true) with check (true);
create policy app_rpc_access on app_private.match_settlements to app_rpc using (true) with check (true);
grant select, insert, update on app_private.player_stats, app_private.monthly_wins to app_rpc;
grant select, insert on app_private.match_settlements to app_rpc;

create function app_private.round_elo_delta(value numeric) returns integer
language sql immutable strict set search_path = ''
return round(value)::integer;

create function app_private.elo_delta(own_rating integer, opponent_rating integer, score numeric) returns integer
language sql immutable strict set search_path = ''
as $$
  select app_private.round_elo_delta(32 * (score - case
    when difference >= 0 then odds / (1 + odds)
    else 1 / (1 + odds)
  end))
  from (select opponent_rating::numeric - own_rating as difference) ratings
  cross join lateral (select power(10::numeric, -abs(difference) / 400) as odds) expected
$$;

create function app_private.win_percentage(wins bigint, matches bigint) returns numeric
language sql immutable strict set search_path = ''
return round(wins * 100::numeric / nullif(matches, 0), 1);

create function app_private.jst_month(at_time timestamptz) returns date
language sql immutable strict set search_path = ''
return date_trunc('month', at_time at time zone 'Asia/Tokyo')::date;

create or replace function app_private.current_rating(actor_id uuid) returns integer
language sql stable set search_path = ''
as $$
  select coalesce(s.rating, 1500) from app_private.accounts a
  left join app_private.player_stats s on s.account_id = a.id and s.mode = 'random'
  where a.id = actor_id and a.registered_at is not null
$$;

create or replace function app_private.recovery_comparison(actor_id uuid) returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'matches', coalesce((select sum(s.matches) from app_private.player_stats s where s.account_id = a.id), 0),
    'rating', app_private.current_rating(a.id)))
  from app_private.accounts a where a.id = actor_id
$$;

-- Called under the admission guard inside the terminal transaction.
create function app_private.settle_match(
  target_match uuid, first_attempt integer, second_attempt integer, processed_at timestamptz
) returns void
language plpgsql volatile set search_path = ''
as $$
declare
  game app_private.matches;
  player record;
  prior app_private.player_stats;
  updated app_private.player_stats;
  first_rating integer;
  second_rating integer;
  delta integer;
  player_delta integer;
  solved_in integer;
  is_win boolean;
  is_loss boolean;
  is_draw boolean;
  winning_month date;
  best text[];
  results jsonb := '{}'::jsonb;
begin
  select * into game from app_private.matches where id = target_match;
  if game.state is distinct from 'finished' or exists (
    select from app_private.match_settlements where match_id = target_match
  ) then return; end if;

  select max(rating) filter (where slot = 1), max(rating) filter (where slot = 2)
    into first_rating, second_rating
  from app_private.match_players where match_id = target_match;
  if (select count(*) from app_private.match_players where match_id = target_match) <> 2 then
    raise exception using errcode = 'HB001', message = 'inconsistent match roster';
  end if;
  if game.mode = 'random' then
    delta := app_private.elo_delta(first_rating, second_rating, case game.winner_slot
      when 1 then 1 when 2 then 0 else 0.5 end);
  end if;

  insert into app_private.player_stats (account_id, mode, rating, highest_rating)
  select account_id, game.mode,
    case when game.mode = 'random' then 1500 end, case when game.mode = 'random' then 1500 end
  from app_private.match_players where match_id = target_match order by account_id
  on conflict (account_id, mode) do nothing;

  perform 1 from app_private.player_stats s
  join app_private.match_players p on p.account_id = s.account_id
  where p.match_id = target_match and s.mode = game.mode order by s.account_id for update of s;
  if game.mode = 'random' and exists (
    select from app_private.match_players p join app_private.player_stats s on s.account_id = p.account_id
    where p.match_id = target_match and s.mode = game.mode
      and (p.rating is null or s.rating is distinct from p.rating)
  ) then raise exception using errcode = 'HB001', message = 'inconsistent starting rating'; end if;

  is_draw := game.winner_slot is null;
  winning_month := app_private.jst_month(game.ended_at);
  for player in select * from app_private.match_players where match_id = target_match order by account_id loop
    select * into strict prior from app_private.player_stats where account_id = player.account_id and mode = game.mode;
    is_win := coalesce(player.slot = game.winner_slot, false);
    is_loss := not (is_win or is_draw);
    solved_in := case player.slot when 1 then first_attempt else second_attempt end;
    player_delta := case player.slot when 1 then delta else -delta end;
    update app_private.player_stats set
      matches = prior.matches + 1,
      wins = prior.wins + is_win::integer,
      losses = prior.losses + is_loss::integer,
      draws = prior.draws + is_draw::integer,
      current_streak = case when is_win then prior.current_streak + 1 else 0 end,
      longest_streak = greatest(prior.longest_streak, case when is_win then prior.current_streak + 1 else 0 end),
      best_attempts = least(prior.best_attempts, solved_in),
      rating = prior.rating + player_delta,
      highest_rating = greatest(prior.highest_rating, prior.rating + player_delta)
    where account_id = player.account_id and mode = game.mode returning * into updated;

    if is_win and winning_month = app_private.jst_month(processed_at) then
      insert into app_private.monthly_wins as m (account_id,mode,month_start,wins)
      values (player.account_id,game.mode,winning_month,1)
      on conflict (account_id, mode) do update set month_start = excluded.month_start,
        wins = case when m.month_start = excluded.month_start then m.wins + 1 else 1 end
      where m.month_start <= excluded.month_start;
    end if;

    best := array_remove(array[
      case when updated.longest_streak > prior.longest_streak then 'streak' end,
      case when updated.highest_rating > prior.highest_rating then 'rating' end,
      case when updated.best_attempts is distinct from prior.best_attempts then 'attempts' end
    ], null);
    results := results || jsonb_build_object(player.slot::text, jsonb_strip_nulls(jsonb_build_object(
      'ratingBefore', prior.rating, 'ratingAfter', updated.rating, 'ratingDelta', player_delta,
      'matches', updated.matches, 'becameOfficial', game.mode = 'random' and updated.matches = 5, 'best', best)));
  end loop;

  insert into app_private.match_settlements (match_id, result_by_slot) values (target_match, results);
end;
$$;

grant execute on function app_private.round_elo_delta(numeric),
  app_private.elo_delta(integer,integer,numeric), app_private.win_percentage(bigint,bigint),
  app_private.jst_month(timestamptz), app_private.settle_match(uuid,integer,integer,timestamptz) to app_rpc;
