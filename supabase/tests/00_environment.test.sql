begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, pg_catalog;

select plan(7);
select is(current_setting('server_version_num')::integer / 10000, 17, 'T01 PostgreSQL major version');
select has_extension('pgcrypto', 'T01 pgcrypto is installed');
select has_extension('pg_cron', 'T01 pg_cron is installed');
select has_extension('pg_net', 'T01 pg_net is installed');

select lives_ok(
  $$select cron.schedule('t01-compatibility', '5 seconds', 'select 1')$$,
  'T01 pg_cron accepts five-second schedules'
);
select is(
  (select schedule from cron.job where jobname = 't01-compatibility'),
  '5 seconds',
  'T01 pg_cron stores the seconds schedule'
);

-- The queued request disappears on rollback before pg_net sends it.
select ok(
  net.http_post('http://127.0.0.1/', '{}'::jsonb, timeout_milliseconds => 1000) > 0,
  'T01 pg_net accepts asynchronous JSON POST and returns a request ID'
);
select * from finish();
rollback;
