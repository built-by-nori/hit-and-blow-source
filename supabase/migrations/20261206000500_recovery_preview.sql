create table app_private.recovery_keys (
  account_id uuid primary key references app_private.accounts,
  lookup_id bytea not null unique check (octet_length(lookup_id) = 16),
  secret_digest bytea not null check (octet_length(secret_digest) = 32),
  generation integer not null check (generation > 0)
);

create table app_private.recovery_challenges (
  id uuid primary key default gen_random_uuid(),
  auth_user_id uuid not null references app_private.auth_bindings on delete cascade,
  binding_generation integer not null check (binding_generation > 0),
  current_account_id uuid not null references app_private.accounts,
  target_account_id uuid not null references app_private.recovery_keys(account_id),
  key_generation integer not null check (key_generation > 0),
  expires_at timestamptz not null,
  consumed_at timestamptz,
  check (current_account_id <> target_account_id)
);
create index recovery_challenges_target_idx on app_private.recovery_challenges(target_account_id);
create index recovery_challenges_expiry_idx on app_private.recovery_challenges(expires_at);

alter table app_private.recovery_keys enable row level security;
alter table app_private.recovery_challenges enable row level security;
create policy app_rpc_access on app_private.recovery_keys to app_rpc using (true) with check (true);
create policy app_rpc_access on app_private.recovery_challenges to app_rpc using (true) with check (true);
grant select, insert, update, delete on app_private.recovery_keys, app_private.recovery_challenges to app_rpc;

-- Resolve the extension functions at definition time, as with the Auth helper.
create function app_private.secure_bytes(length integer) returns bytea
language sql volatile strict set search_path = ''
return extensions.gen_random_bytes(length);

create function app_private.sha256(secret bytea) returns bytea
language sql immutable strict set search_path = ''
return extensions.digest(secret, 'sha256');

create function app_private.base64url(data bytea) returns text
language sql immutable strict set search_path = ''
return rtrim(translate(encode(data, 'base64'), '+/', '-_'), '=');

create function app_private.recovery_key_parts(raw_key text)
returns table (lookup_id bytea, secret_digest bytea)
language plpgsql immutable strict set search_path = ''
as $$
declare
  lookup_part bytea;
  secret_part bytea;
begin
  if octet_length(raw_key) <> 68 or raw_key collate "C" !~ '^1[.][A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]{43}$' then
    return;
  end if;
  lookup_part := decode(translate(split_part(raw_key, '.', 2), '-_', '+/') || '==', 'base64');
  secret_part := decode(translate(split_part(raw_key, '.', 3), '-_', '+/') || '=', 'base64');
  if split_part(raw_key, '.', 2) = app_private.base64url(lookup_part)
    and split_part(raw_key, '.', 3) = app_private.base64url(secret_part) then
    return query select lookup_part, app_private.sha256(secret_part);
  end if;
end;
$$;

create function app_private.recovery_target(lookup_part bytea, digest_part bytea)
returns table (account_id uuid, generation integer)
language sql stable set search_path = ''
as $$
  select k.account_id, k.generation from app_private.recovery_keys k
  where k.lookup_id = lookup_part and octet_length(digest_part) = 32
    and (select bit_or(get_byte(k.secret_digest, i) # get_byte(digest_part, i)) from generate_series(0,31) i) = 0
$$;

-- T09 calls this under the binding and both account locks before consuming the challenge.
create function app_private.valid_recovery_challenge(
  challenge_id uuid, auth_id uuid, current_id uuid, expected_generation integer, observed_at timestamptz
) returns setof app_private.recovery_challenges
language sql stable set search_path = ''
as $$
  select c.* from app_private.recovery_challenges c
  join app_private.recovery_keys k on k.account_id = c.target_account_id and k.generation = c.key_generation
  join app_private.auth_bindings b on b.auth_user_id = c.auth_user_id
    and b.account_id = c.current_account_id and b.generation = c.binding_generation
  where c.id = challenge_id and c.auth_user_id = auth_id and c.current_account_id = current_id
    and c.binding_generation = expected_generation and c.consumed_at is null
    and app_private.before_deadline(observed_at, c.expires_at)
$$;

-- T05 supplies the retained aggregates here once match settlement is implemented.
create function app_private.recovery_comparison(actor_id uuid) returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_strip_nulls(jsonb_build_object('matches', 0,
    'rating', case when a.registered_at is not null then 1500 end))
  from app_private.accounts a where a.id = actor_id
$$;

create function app_private.has_recovery_key(actor_id uuid) returns boolean
language sql stable set search_path = ''
as $$ select exists (select from app_private.recovery_keys where account_id = actor_id) $$;

create or replace function app_private.bootstrap_profile(actor_id uuid, current_binding integer) returns jsonb
language sql stable set search_path = ''
as $$
  select app_private.actor_name(actor_id) || jsonb_build_object(
    'bindingGeneration', current_binding, 'participationGeneration', participation_generation,
    'hasRecoveryKey', app_private.has_recovery_key(actor_id))
  from app_private.accounts where id = actor_id
$$;

create function api.issue_recovery(payload jsonb) returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  generation integer := app_private.rpc_generation(payload->'bindingGeneration');
  operation uuid := app_private.rpc_uuid(payload->>'operationId');
  replacing boolean := coalesce(payload->'replaceConfirmed' = 'true'::jsonb, false);
  kind text := case when replacing then 'reissue_recovery' else 'issue_recovery' end;
  actor record;
  receipt record;
  decision api.reason_code;
  at_time timestamptz;
  lookup_part bytea;
  secret_part bytea;
begin
  perform app_private.no_store();
  if not app_private.rpc_payload(payload, 512, array['bindingGeneration','operationId','replaceConfirmed'])
    or generation is null or operation is null
    or (payload ? 'replaceConfirmed' and jsonb_typeof(payload->'replaceConfirmed') <> 'boolean') then
    return app_private.rpc_result('invalid_input');
  end if;
  select * into actor from app_private.lock_actor(generation, false);
  if actor.reason <> 'ok' then return app_private.rpc_result(actor.reason); end if;
  perform app_private.lock_accounts(array[actor.account_id]);
  select * into receipt from app_private.find_command_receipt(actor.account_id, actor.auth_user_id, generation, operation, kind, null);
  if receipt.reason = 'ok' then
    return app_private.rpc_result('ok') || jsonb_build_object('hasRecoveryKey', true);
  end if;
  if receipt.reason <> 'not_found' then return app_private.rpc_result(receipt.reason); end if;

  at_time := clock_timestamp();
  decision := app_private.take_rate_limit('recovery_issue', actor.auth_user_id, actor.account_id, at_time);
  if decision <> 'ok' then return app_private.rpc_result(decision); end if;
  if app_private.has_recovery_key(actor.account_id) <> replacing then return app_private.rpc_result('stale_state'); end if;

  secret_part := app_private.secure_bytes(32);
  loop
    lookup_part := app_private.secure_bytes(16);
    begin
      insert into app_private.recovery_keys as current_key (account_id, lookup_id, secret_digest, generation)
      values (actor.account_id, lookup_part, app_private.sha256(secret_part), 1)
      on conflict (account_id) do update
        set lookup_id = excluded.lookup_id, secret_digest = excluded.secret_digest, generation = current_key.generation + 1;
      exit;
    exception when unique_violation then
      -- Another account already has this randomly generated lookup ID.
    end;
  end loop;
  delete from app_private.recovery_challenges where target_account_id = actor.account_id and consumed_at is null;
  insert into app_private.command_receipts
    (account_id, operation_id, auth_user_id, binding_generation, operation_kind, accepted_at)
  values (actor.account_id, operation, actor.auth_user_id, generation, kind, at_time);
  return app_private.rpc_result('ok') || jsonb_build_object('hasRecoveryKey', true,
    'key', '1.' || app_private.base64url(lookup_part) || '.' || app_private.base64url(secret_part));
exception when others then return app_private.rpc_result('internal_error');
end;
$$;

create function api.preview_recovery(payload jsonb) returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  generation integer := app_private.rpc_generation(payload->'bindingGeneration');
  actor record;
  parts record;
  target record;
  decision api.reason_code;
  target_id uuid;
  challenge app_private.recovery_challenges;
begin
  perform app_private.no_store();
  if not app_private.rpc_payload(payload, 512, array['bindingGeneration','key']) or generation is null then
    return app_private.rpc_result('invalid_input');
  end if;
  select * into actor from app_private.lock_actor(generation, false);
  if actor.reason <> 'ok' then return app_private.rpc_result(actor.reason); end if;

  select * into parts from app_private.recovery_key_parts(
    case when jsonb_typeof(payload->'key') = 'string' then payload->>'key' end);
  if found then
    select account_id into target_id from app_private.recovery_target(parts.lookup_id, parts.secret_digest);
  end if;
  perform app_private.lock_accounts(array[actor.account_id, target_id]);
  decision := app_private.take_rate_limit('recovery_preview', actor.auth_user_id, actor.account_id, clock_timestamp());
  if decision <> 'ok' then return app_private.rpc_result(decision); end if;
  if parts.lookup_id is null then return app_private.rpc_result('invalid_input'); end if;
  if target_id is null or target_id = actor.account_id then return app_private.rpc_result('not_found'); end if;

  select * into target from app_private.recovery_target(parts.lookup_id, parts.secret_digest) t where t.account_id = target_id;
  if not found then return app_private.rpc_result('not_found'); end if;
  insert into app_private.recovery_challenges
    (auth_user_id, binding_generation, current_account_id, target_account_id, key_generation, expires_at)
  values (actor.auth_user_id, generation, actor.account_id, target_id, target.generation, clock_timestamp() + interval '5 minutes')
  returning * into challenge;
  return app_private.rpc_result('ok') || jsonb_build_object('challengeId', challenge.id, 'expiresAt', challenge.expires_at,
    'current', app_private.recovery_comparison(actor.account_id), 'target', app_private.recovery_comparison(target_id),
    'hasRecoveryKey', app_private.has_recovery_key(actor.account_id));
exception when others then return app_private.rpc_result('internal_error');
end;
$$;

grant execute on function app_private.secure_bytes(integer), app_private.sha256(bytea), app_private.base64url(bytea),
  app_private.recovery_key_parts(text), app_private.recovery_target(bytea,bytea),
  app_private.valid_recovery_challenge(uuid,uuid,uuid,integer,timestamptz),
  app_private.recovery_comparison(uuid), app_private.has_recovery_key(uuid) to app_rpc;

grant execute on function api.issue_recovery(jsonb), api.preview_recovery(jsonb) to authenticated;

grant create on schema api to app_rpc;
alter function api.issue_recovery(jsonb) owner to app_rpc;
alter function api.preview_recovery(jsonb) owner to app_rpc;
revoke create on schema api from app_rpc;
