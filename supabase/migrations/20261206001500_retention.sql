create function app_private.prune_expired(synthetic_time timestamptz default null) returns void
language plpgsql volatile set search_path=''
as $$
declare at_time timestamptz := app_private.lock_admission();
begin
  at_time := coalesce(synthetic_time,at_time);
  perform app_private.prepare_participant(null,at_time);

  delete from app_private.matches where id in (
    select id from app_private.matches where expires_at<=at_time order by expires_at,id limit 500
  );
  delete from app_private.rooms where closed_at<=at_time-interval '24 hours';
  delete from app_private.wait_notices where expires_at<=at_time;
  delete from app_private.command_receipts
    where admission_generation is not null and accepted_at<=at_time-interval '24 hours';
  delete from app_private.recovery_receipts where accepted_at<=at_time-interval '24 hours';
  delete from app_private.name_candidates where expires_at<=at_time;
  delete from app_private.recovery_challenges where expires_at<=at_time;
  delete from app_private.rate_limits where window_started_at <= at_time - case rate_group
    when 'recovery_preview' then interval '10 minutes'
    when 'recovery_issue' then interval '10 minutes'
    when 'match_command' then interval '10 seconds'
    else interval '1 minute'
  end;
  delete from app_private.monthly_wins where month_start<app_private.jst_month(at_time);
end
$$;

select cron.schedule('hit-and-blow-retention','17 * * * *','select app_private.prune_expired()');
