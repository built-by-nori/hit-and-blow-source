alter table app_private.recovery_receipts
  add column challenge_id uuid,
  add column loss_confirmed boolean,
  add check ((challenge_id is null)=(loss_confirmed is null));

create function app_private.recovery_confirmation(
  expected_generation integer,operation uuid,target_challenge uuid,loss_confirmed boolean,synthetic_time timestamptz default null
) returns jsonb
language plpgsql volatile set search_path=''
as $$
declare
  auth_id uuid := app_private.anonymous_auth_user();
  binding app_private.auth_bindings;
  receipt app_private.recovery_receipts;
  challenge app_private.recovery_challenges;
  at_time timestamptz;
begin
  if auth_id is null then return app_private.rpc_result('auth_required'); end if;
  at_time := app_private.lock_admission();
  at_time := coalesce(synthetic_time,at_time);
  perform app_private.lock_bindings(array[auth_id]);
  select * into binding from app_private.auth_bindings where auth_user_id=auth_id;
  if binding.auth_user_id is null then return app_private.rpc_result('auth_required'); end if;

  select * into receipt from app_private.recovery_receipts
    where auth_user_id=auth_id and operation_id=operation and challenge_id is not null and accepted_at>at_time-interval '24 hours';
  if found then
    if receipt.binding_generation<>binding.generation then return app_private.rpc_result('stale_binding'); end if;
    if (receipt.binding_generation-1,receipt.challenge_id,receipt.loss_confirmed)
      is distinct from (expected_generation,target_challenge,loss_confirmed) then
      return app_private.rpc_result('operation_conflict');
    end if;
    return app_private.rpc_result('ok') || jsonb_build_object('restored',true,'bindingGeneration',binding.generation);
  end if;
  if binding.generation<>expected_generation then return app_private.rpc_result('stale_binding'); end if;

  select * into challenge from app_private.valid_recovery_challenge(
    target_challenge,auth_id,binding.account_id,expected_generation,at_time);
  if not found then return app_private.rpc_result('not_found'); end if;
  perform app_private.lock_accounts(array(
    select account_id from app_private.active_participations
    union select binding.account_id
    union select challenge.target_account_id
  ));
  select * into challenge from app_private.valid_recovery_challenge(
    target_challenge,auth_id,binding.account_id,expected_generation,at_time);
  if not found then return app_private.rpc_result('not_found'); end if;
  if not app_private.has_recovery_key(binding.account_id) and not loss_confirmed then
    return app_private.rpc_result('invalid_input');
  end if;

  perform app_private.expire_waits(at_time);
  perform app_private.expire_spectators(at_time);
  if exists (select from app_private.active_participations where account_id=binding.account_id) then
    return app_private.rpc_result('stale_state');
  end if;

  perform app_private.close_rematch_on_departure(binding.account_id);
  update app_private.recovery_challenges set consumed_at=at_time where id=target_challenge;
  update app_private.auth_bindings set account_id=challenge.target_account_id,
    generation=generation+1,topic_id=gen_random_uuid() where auth_user_id=auth_id returning * into binding;
  insert into app_private.recovery_receipts (auth_user_id,operation_id,binding_generation,accepted_at,challenge_id,loss_confirmed)
    values (auth_id,operation,binding.generation,at_time,target_challenge,loss_confirmed);

  return app_private.rpc_result('ok') || jsonb_build_object('restored',true) ||
    app_private.bootstrap_profile(binding.account_id,binding.generation);
end
$$;

create function api.confirm_recovery(payload jsonb) returns jsonb
language plpgsql volatile security definer set search_path=''
as $$
declare
  generation integer := app_private.rpc_generation(payload->'bindingGeneration');
  operation uuid := app_private.rpc_uuid(payload->>'operationId');
  challenge uuid := app_private.rpc_uuid(payload->>'challengeId');
begin
  perform app_private.no_store();
  if not app_private.rpc_payload(payload,512,array['bindingGeneration','operationId','challengeId','switchConfirmed','lossConfirmed'])
    or generation is null or operation is null or challenge is null
    or payload->'switchConfirmed' is distinct from 'true'::jsonb
    or (payload?'lossConfirmed' and jsonb_typeof(payload->'lossConfirmed')<>'boolean') then
    return app_private.rpc_result('invalid_input');
  end if;
  return app_private.recovery_confirmation(generation,operation,challenge,coalesce(payload->'lossConfirmed'='true'::jsonb,false));
exception when others then return app_private.rpc_result('internal_error');
end
$$;

create function api.recovery_status(payload jsonb) returns jsonb
language plpgsql volatile security definer set search_path=''
as $$
declare
  operation uuid := app_private.rpc_uuid(payload->>'operationId');
  auth_id uuid := app_private.anonymous_auth_user();
  current_generation integer;
begin
  perform app_private.no_store();
  if not app_private.rpc_payload(payload,128,array['operationId']) or operation is null then
    return app_private.rpc_result('invalid_input');
  end if;
  if auth_id is null then return app_private.rpc_result('auth_required'); end if;
  select b.generation into current_generation
  from app_private.recovery_receipts r join app_private.auth_bindings b using(auth_user_id)
  where r.auth_user_id=auth_id and r.operation_id=operation and r.binding_generation=b.generation
    and r.challenge_id is not null
    and r.accepted_at>statement_timestamp()-interval '24 hours';
  if not found then return app_private.rpc_result('not_found'); end if;
  return app_private.rpc_result('ok') || jsonb_build_object('restored',true,'bindingGeneration',current_generation);
end
$$;

grant execute on function app_private.recovery_confirmation(integer,uuid,uuid,boolean,timestamptz) to app_rpc;
grant execute on function api.confirm_recovery(jsonb),api.recovery_status(jsonb) to authenticated;
grant create on schema api to app_rpc;
alter function api.confirm_recovery(jsonb) owner to app_rpc;
alter function api.recovery_status(jsonb) owner to app_rpc;
revoke create on schema api from app_rpc;
