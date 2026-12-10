-- Distinguish deadline observation from a hold that also blocks player commands.
create or replace function app_private.participation_view(actor_id uuid, observed_at timestamptz) returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_strip_nulls(jsonb_build_object('participationGeneration',a.participation_generation,'serverTime',observed_at,
    'lastResult',case when app_private.result_match_role(a.id,ended.id,observed_at) is not null
      then jsonb_build_object('matchId',ended.id,'state',ended.state) end,
    'participation', coalesce(
      case
        when p.room_id is not null and r.closed_at is null and app_private.before_deadline(observed_at,r.wait_expires_at)
          and (p.role='player' or coalesce(app_private.spectator_until(p.id,p.absent_since),'infinity'::timestamptz)>observed_at) then
          jsonb_build_object('id', p.id, 'state','waiting_room','mode','room','role',p.role,
            'waitId',r.id,'code',r.code,'deadlineAt',r.wait_expires_at,'version',r.state_version,
            'players',(select jsonb_build_array(jsonb_build_object('nameEn',host.public_user_id,
              'nameJa', coalesce(host.name_ja,host.public_user_id))) from app_private.accounts host where host.id=r.host_account_id),
            'spectators',(select count(*) from app_private.active_participations room_viewer
              where room_viewer.room_id=r.id and room_viewer.role='spectator'
                and coalesce(app_private.spectator_until(room_viewer.id,room_viewer.absent_since),'infinity'::timestamptz)>observed_at))
        when p.random_wait_id is not null and app_private.before_deadline(observed_at,w.expires_at) then
          jsonb_build_object('id',p.id,'state','waiting_random','mode','random','role',p.role,
            'waitId',w.id,'deadlineAt',w.expires_at)
        when m.id is not null and app_private.live_match_role(a.id,m.id,observed_at) is not null then
          jsonb_strip_nulls(jsonb_build_object('id',p.id,'state',m.state,'mode',m.mode,'role',p.role,
            'matchId',m.id,'code',match_room.code,'deadlineAt',m.deadline_at,'version',m.state_version,
            'historyTail',coalesce((select max(turn_no) from app_private.guesses where match_id=m.id),0),
            'phaseStartedAt',m.phase_started_at,'turnNo',m.turn_no,'turnSlot',m.turn_slot,'finalTurn',m.final_turn,
            'status',case when observed_at>=m.deadline_at or incident.kind is not null
              then 'checking' end,
            'changesBlocked',case when observed_at>=m.deadline_at or incident.kind is not null
              then observed_at>=m.deadline_at or incident.kind in ('management','inconsistent') end,
            'mySecret',case when p.role='player' then (
              select s.digits from app_private.match_secrets s
              join app_private.match_players mp on (mp.match_id,mp.slot)=(s.match_id,s.player_slot)
              where mp.match_id=m.id and mp.account_id=a.id) end,
            'players',(select jsonb_agg(jsonb_build_object('nameEn',mp.name_en,'nameJa',mp.name_ja,
              'rating',mp.rating,'slot',mp.slot,'ready',s.player_slot is not null,
              'attempts',coalesce((select max(attempt_no) from app_private.guesses
                where match_id=mp.match_id and player_slot=mp.slot),0)) order by mp.slot)
              from app_private.match_players mp left join app_private.match_secrets s
                on (mp.match_id,mp.slot)=(s.match_id,s.player_slot) where mp.match_id=m.id),
            'spectators',(select count(*) from app_private.active_participations where match_id = m.id and role = 'spectator'
              and coalesce(app_private.spectator_until(id,absent_since),'infinity'::timestamptz)>observed_at)))
      end,
      case when n.expires_at > observed_at then jsonb_build_object('state','wait_ended','mode',n.mode,
        'waitId',n.wait_id,'endReason',n.reason,'endedAt',n.ended_at) end,
      jsonb_build_object('state','none'))))
  from app_private.accounts a
  left join app_private.active_participations p on p.account_id = a.id
  left join app_private.rooms r on r.id = p.room_id
  left join app_private.random_waits w on w.id = p.random_wait_id
  left join app_private.matches m on m.id = p.match_id
  left join app_private.rooms match_room on match_room.id = m.room_id
  left join app_private.wait_notices n on n.account_id = a.id
  left join app_private.matches ended on ended.id=a.last_ended_match_id
  left join app_private.match_incidents incident on (incident.match_id,incident.turn_no)=(m.id,m.turn_no)
    and incident.phase_started_at=m.phase_started_at and incident.confirmed_through is null
  where a.id = actor_id
$$;

-- A viewer with a capacity outcome can retry normal admission to the same room.
create or replace function app_private.rematch_view(actor_id uuid,target uuid,at_time timestamptz) returns jsonb
language sql stable set search_path=''
as $$
  select coalesce((
    select jsonb_build_object('rematch',jsonb_strip_nulls(jsonb_build_object(
      'status',case when o.status='open' and at_time>=o.deadline_at then 'expired' else o.status end,
      'deadlineAt',o.deadline_at,'firstWants',o.first_wants,'secondWants',o.second_wants,
      'mySlot',p.slot,'watchId',case when o.status='open' then w.id end,
      'watchWants',case when o.status='open' then w.wants end,'watchStatus',w.outcome,
      'watchRetryCode',case when w.outcome='full' and next_game.ended_at is null and at_time<next_game.deadline_at
        then retry_room.code end,
      'nextMatchId',case when active.match_id=o.next_match_id then active.match_id end)))
    from app_private.rematch_offers o
    left join app_private.match_players p on p.match_id=o.match_id and p.account_id=actor_id
    left join app_private.rematch_watch w on w.match_id=o.match_id and w.account_id=actor_id
      and (w.outcome is not null or (o.status='open' and at_time<o.deadline_at
        and app_private.spectator_until(w.id,w.joined_at)>at_time))
    left join app_private.active_participations active on active.account_id=actor_id
    left join app_private.matches next_game on next_game.id=o.next_match_id
    left join app_private.rooms retry_room on retry_room.id=next_game.room_id
      and retry_room.current_match_id=next_game.id and retry_room.closed_at is null
    where o.match_id=target and app_private.result_match_role(actor_id,target,at_time) is not null
  ),'{}'::jsonb)
$$;
