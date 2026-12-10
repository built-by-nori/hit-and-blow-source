-- Resolve the two Auth functions when creating the helper as postgres.
-- The execution role needs no lookup access to the managed auth schema.
create function app_private.anonymous_auth_user() returns uuid
language sql stable set search_path = ''
return case when auth.jwt()->>'role' = 'authenticated'
  and auth.jwt()->'is_anonymous' = 'true'::jsonb then auth.uid() end;

create function app_private.current_actor(
  expected_generation integer, require_registered boolean
) returns table (
  reason api.reason_code, auth_user_id uuid, account_id uuid, binding_generation integer, participation_generation integer
)
language sql stable set search_path = ''
as $$
  select decision.reason,
    case when decision.reason = 'ok' then b.auth_user_id end,
    case when decision.reason = 'ok' then b.account_id end,
    case when decision.reason = 'ok' then b.generation end,
    case when decision.reason = 'ok' then a.participation_generation end
  from (select app_private.anonymous_auth_user() as id) subject
  left join app_private.auth_bindings b on b.auth_user_id = subject.id
  left join app_private.accounts a on a.id = b.account_id
  cross join lateral (
    select (case
      when b.auth_user_id is null then 'auth_required'
      when b.generation is distinct from expected_generation then 'stale_binding'
      when require_registered and a.registered_at is null then 'registration_required'
      else 'ok'
    end)::api.reason_code as reason
  ) decision
$$;

-- All admission and match mutations acquire this row first, then binding,
-- account, affected match or other target, and finally aggregate rows.
create function app_private.lock_admission() returns timestamptz
language plpgsql volatile set search_path = ''
as $$
begin
  perform 1 from app_private.admission_settings where singleton for update;
  if not found then
    raise exception 'Admission settings row is missing';
  end if;
  return pg_catalog.clock_timestamp();
end;
$$;

create function app_private.lock_bindings(auth_user_ids uuid[]) returns void
language sql volatile set search_path = ''
as $$
  select from app_private.auth_bindings b
  where b.auth_user_id = any(auth_user_ids)
  order by b.auth_user_id
  for update
$$;

create function app_private.lock_accounts(account_ids uuid[]) returns void
language sql volatile set search_path = ''
as $$
  select from app_private.accounts a
  where a.id = any(account_ids)
  order by a.id
  for update
$$;

create function app_private.set_admission_limit(new_limit integer) returns api.reason_code
language plpgsql volatile security definer set search_path = ''
as $$
begin
  if new_limit is null or new_limit not between 0 and 50 then
    return 'invalid_input';
  end if;
  perform app_private.lock_admission();
  update app_private.admission_settings set max_participants = new_limit where singleton;
  return 'ok';
end;
$$;
grant execute on function app_private.set_admission_limit(integer) to app_operator;
grant create on schema app_private to app_rpc;
alter function app_private.set_admission_limit(integer) owner to app_rpc;
revoke create on schema app_private from app_rpc;

create function app_private.phase_deadline(phase app_private.match_state, transition_at timestamptz)
returns timestamptz
language sql stable strict set search_path = ''
as $$
  select transition_at + case phase
    when 'setup' then interval '60 seconds'
    when 'playing' then interval '90 seconds'
  end
$$;

create function app_private.before_deadline(accepted_at timestamptz, deadline timestamptz) returns boolean
language sql immutable set search_path = ''
as $$
  select coalesce(accepted_at < deadline, false)
$$;

create function app_private.active_match_role(actor_id uuid, target_match uuid)
returns app_private.participation_role
language sql stable set search_path = ''
as $$
  select p.role
  from app_private.active_participations p
  join app_private.matches m on m.id = p.match_id
  where p.account_id = actor_id and m.id = target_match and m.state in ('setup', 'playing')
    and (
      p.role = 'spectator' or exists (
        select from app_private.match_players mp
        where mp.match_id = m.id and mp.account_id = p.account_id
      )
    )
$$;

create function app_private.result_match_role(actor_id uuid, target_match uuid, observed_at timestamptz)
returns app_private.participation_role
language sql stable set search_path = ''
as $$
  select (case
    when exists (select from app_private.match_players p where p.match_id = m.id and p.account_id = actor_id) then 'player'
    when exists (select from app_private.result_audience a where a.match_id = m.id and a.account_id = actor_id) then 'spectator'
  end)::app_private.participation_role
  from app_private.matches m
  where m.id = target_match and m.ended_at <= observed_at and observed_at < m.expires_at
$$;

create function app_private.rpc_uuid(input text) returns uuid
language sql immutable set search_path = ''
as $$
  select case when octet_length(input) = 36
    and input collate "C" ~ '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'
    then input::uuid end
$$;

create function app_private.rpc_digits(input jsonb) returns boolean
language sql immutable set search_path = ''
as $$
  select coalesce(
    jsonb_typeof(input) = 'string'
    and octet_length(digits) = 3
    and digits collate "C" ~ '^[0-9]{3}$'
    and substr(digits, 1, 1) <> substr(digits, 2, 1)
    and substr(digits, 1, 1) <> substr(digits, 3, 1)
    and substr(digits, 2, 1) <> substr(digits, 3, 1),
    false
  ) from (select input #>> '{}' as digits) parsed
$$;

create function app_private.rpc_payload(input jsonb, max_bytes integer, allowed_keys text[]) returns boolean
language sql immutable set search_path = ''
as $$
  select case
    when jsonb_typeof(input) = 'object' and octet_length(input::text) <= max_bytes
      then not exists (
        select from jsonb_object_keys(input) as allowed(key)
        where (allowed.key = any(allowed_keys)) is not true
      )
    else false
  end
$$;

-- An exact input comparison and the current ACL are checked by the feature
-- before projecting the accepted reference. The lookup stores no payload.
create function app_private.find_command_receipt(
  actor_id uuid,
  auth_id uuid,
  expected_generation integer,
  expected_operation uuid,
  expected_kind text,
  expected_target uuid
) returns table (reason api.reason_code, result_id uuid, result_version bigint)
language sql stable set search_path = ''
as $$
  select decision.reason,
    case when decision.reason = 'ok' then r.result_id end,
    case when decision.reason = 'ok' then r.result_version end
  from (values (expected_operation)) operation(id)
  left join app_private.command_receipts r on r.account_id = actor_id and r.operation_id = operation.id
  cross join lateral (
    select (case
      when r.operation_id is null then 'not_found'
      when (r.auth_user_id, r.binding_generation, r.operation_kind, r.target_id)
        is distinct from (auth_id, expected_generation, expected_kind, expected_target) then 'operation_conflict'
      else 'ok'
    end)::api.reason_code as reason
  ) decision
$$;

create function app_private.take_rate_limit(
  bucket app_private.rate_group, auth_id uuid, actor_id uuid, accepted_at timestamptz
) returns api.reason_code
language plpgsql volatile set search_path = ''
as $$
declare capacity integer;
declare duration interval;
declare recovery boolean := bucket = 'recovery_preview';
begin
  if bucket is null or actor_id is null or accepted_at is null or (recovery and auth_id is null) then
    return 'invalid_input';
  end if;
  select limits.capacity, limits.duration into capacity, duration
  from (values
    ('recovery_preview'::app_private.rate_group, 5, interval '10 minutes'),
    ('name_candidate', 30, interval '1 minute'),
    ('admission', 10, interval '1 minute'),
    ('recovery_issue', 3, interval '10 minutes'),
    ('match_command', 20, interval '10 seconds')
  ) as limits(group_name, capacity, duration)
  where limits.group_name = bucket;

  -- Lock both recovery buckets in auth-before-account order. A rejected attempt
  -- consumes neither bucket; a processed failure is returned normally by the caller.
  if recovery then
    insert into app_private.rate_limits values ('auth', auth_id, bucket, accepted_at, 0)
    on conflict do nothing;
  end if;
  insert into app_private.rate_limits values ('account', actor_id, bucket, accepted_at, 0)
  on conflict do nothing;

  perform 1 from app_private.rate_limits r
  where r.rate_group = bucket and (
    (r.subject_kind = 'account' and r.subject_id = actor_id)
    or (recovery and r.subject_kind = 'auth' and r.subject_id = auth_id)
  )
  order by r.subject_kind, r.subject_id
  for update;

  if exists (
    select from app_private.rate_limits r
    where r.rate_group = bucket and (
      (r.subject_kind = 'account' and r.subject_id = actor_id)
      or (recovery and r.subject_kind = 'auth' and r.subject_id = auth_id)
    ) and accepted_at < r.window_started_at + duration and r.attempts >= capacity
  ) then
    return 'rate_limited';
  end if;

  update app_private.rate_limits r
  set (window_started_at, attempts) = (
    case when accepted_at >= r.window_started_at + duration then accepted_at else r.window_started_at end,
    case when accepted_at >= r.window_started_at + duration then 1 else r.attempts + 1 end
  )
  where r.rate_group = bucket and (
    (r.subject_kind = 'account' and r.subject_id = actor_id)
    or (recovery and r.subject_kind = 'auth' and r.subject_id = auth_id)
  );
  return 'ok';
end;
$$;

grant execute on function app_private.anonymous_auth_user(),
  app_private.current_actor(integer, boolean),
  app_private.lock_admission(),
  app_private.lock_bindings(uuid[]),
  app_private.lock_accounts(uuid[]),
  app_private.phase_deadline(app_private.match_state, timestamptz),
  app_private.before_deadline(timestamptz, timestamptz),
  app_private.active_match_role(uuid, uuid),
  app_private.result_match_role(uuid, uuid, timestamptz),
  app_private.rpc_uuid(text),
  app_private.rpc_digits(jsonb),
  app_private.rpc_payload(jsonb, integer, text[]),
  app_private.find_command_receipt(uuid, uuid, integer, uuid, text, uuid),
  app_private.take_rate_limit(app_private.rate_group, uuid, uuid, timestamptz)
to app_rpc;
