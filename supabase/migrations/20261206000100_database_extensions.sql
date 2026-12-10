create schema api;
revoke all on schema api from public;
grant usage on schema api to anon, authenticated;

create extension if not exists pgcrypto with schema extensions;
create extension if not exists pg_cron with schema pg_catalog;
create extension if not exists pg_net with schema extensions;
