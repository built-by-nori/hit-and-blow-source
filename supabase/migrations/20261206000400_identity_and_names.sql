create type app_private.name_category as enum ('adjective', 'animal', 'role');

create table app_private.name_words (
  version integer not null,
  category app_private.name_category not null,
  id text not null,
  word text not null,
  ja text not null,
  connected_ja text not null,
  primary key (version, category, id),
  check (word collate "C" ~ '^[A-Z][A-Za-z]+$' and id = lower(word collate "C"))
);

create table app_private.prohibited_name_pairs (
  version integer not null,
  adjective_id text not null,
  animal_id text not null,
  adjective_category app_private.name_category generated always as ('adjective') stored,
  animal_category app_private.name_category generated always as ('animal') stored,
  primary key (version, adjective_id, animal_id),
  foreign key (version, adjective_category, adjective_id) references app_private.name_words,
  foreign key (version, animal_category, animal_id) references app_private.name_words
);

-- The supported dictionary version is immutable once released.
create function app_private.name_dictionary_version() returns integer
language sql immutable set search_path = ''
return 1;

-- Approved dictionary blob 4649fc7041768cd0263709191fbf906c55fd8ee8 and joining rules in
-- external-design blob 99a4bc32000a59ef172ecd83be212c112dc1db62, section 6.5.
insert into app_private.name_words (version, category, id, word, ja, connected_ja) values
  (1, 'adjective', 'happy', 'Happy', '幸せ', '幸せな'),
  (1, 'adjective', 'lucky', 'Lucky', '幸運', '幸運な'),
  (1, 'adjective', 'brave', 'Brave', '勇敢', '勇敢な'),
  (1, 'adjective', 'sunny', 'Sunny', '晴れやか', '晴れやかな'),
  (1, 'adjective', 'gentle', 'Gentle', '穏やか', '穏やかな'),
  (1, 'adjective', 'mighty', 'Mighty', '力強い', '力強い'),
  (1, 'adjective', 'swift', 'Swift', '俊敏な', '俊敏な'),
  (1, 'adjective', 'clever', 'Clever', '賢い', '賢い'),
  (1, 'adjective', 'royal', 'Royal', '高貴', '高貴な'),
  (1, 'adjective', 'magic', 'Magic', '魔法', '魔法の'),
  (1, 'adjective', 'kind', 'Kind', '親切', '親切な'),
  (1, 'adjective', 'calm', 'Calm', '落ち着いた', '落ち着いた'),
  (1, 'adjective', 'bright', 'Bright', '明るい', '明るい'),
  (1, 'adjective', 'jolly', 'Jolly', '陽気', '陽気な'),
  (1, 'adjective', 'friendly', 'Friendly', '友好的', '友好的な'),
  (1, 'adjective', 'cheerful', 'Cheerful', '元気', '元気な'),
  (1, 'adjective', 'curious', 'Curious', '好奇心旺盛', '好奇心旺盛な'),
  (1, 'adjective', 'bold', 'Bold', '大胆', '大胆な'),
  (1, 'adjective', 'wise', 'Wise', '知恵のある', '知恵のある'),
  (1, 'adjective', 'cool', 'Cool', 'かっこいい', 'かっこいい'),
  (1, 'adjective', 'sweet', 'Sweet', '愛らしい', '愛らしい'),
  (1, 'adjective', 'proud', 'Proud', '誇らしい', '誇らしい'),
  (1, 'adjective', 'quiet', 'Quiet', '静か', '静かな'),
  (1, 'adjective', 'shiny', 'Shiny', '輝く', '輝く'),
  (1, 'adjective', 'strong', 'Strong', '強い', '強い'),
  (1, 'adjective', 'quick', 'Quick', '素早い', '素早い'),
  (1, 'adjective', 'wild', 'Wild', '野性的', '野性的な'),
  (1, 'adjective', 'merry', 'Merry', '楽しい', '楽しい'),
  (1, 'adjective', 'honest', 'Honest', '正直', '正直な'),
  (1, 'adjective', 'noble', 'Noble', '気高い', '気高い'),
  (1, 'adjective', 'golden', 'Golden', '金色', '金色の'),
  (1, 'adjective', 'silver', 'Silver', '銀色', '銀色の'),
  (1, 'adjective', 'blue', 'Blue', '青色', '青色の'),
  (1, 'adjective', 'red', 'Red', '赤色', '赤色の'),
  (1, 'adjective', 'green', 'Green', '緑色', '緑色の'),
  (1, 'adjective', 'white', 'White', '白色', '白色の'),
  (1, 'adjective', 'black', 'Black', '黒色', '黒色の'),
  (1, 'adjective', 'rainbow', 'Rainbow', '虹色', '虹色の'),
  (1, 'adjective', 'sparkling', 'Sparkling', 'きらめく', 'きらめく'),
  (1, 'adjective', 'dreamy', 'Dreamy', '夢見る', '夢見る'),
  (1, 'adjective', 'peaceful', 'Peaceful', '平和な', '平和な'),
  (1, 'adjective', 'playful', 'Playful', '遊び好き', '遊び好きな'),
  (1, 'adjective', 'funny', 'Funny', 'おもしろい', 'おもしろい'),
  (1, 'adjective', 'lovely', 'Lovely', 'すてきな', 'すてきな'),
  (1, 'adjective', 'smart', 'Smart', '頭のよい', '頭のよい'),
  (1, 'adjective', 'tiny', 'Tiny', '小さな', '小さな'),
  (1, 'adjective', 'giant', 'Giant', '巨大な', '巨大な'),
  (1, 'adjective', 'amazing', 'Amazing', 'すばらしい', 'すばらしい'),
  (1, 'adjective', 'wonderful', 'Wonderful', '見事な', '見事な'),
  (1, 'adjective', 'super', 'Super', 'すごい', 'すごい'),
  (1, 'animal', 'panda', 'Panda', 'パンダ', 'パンダ'),
  (1, 'animal', 'fox', 'Fox', 'キツネ', 'キツネ'),
  (1, 'animal', 'shiba', 'Shiba', '柴犬', '柴犬'),
  (1, 'animal', 'cat', 'Cat', 'ネコ', 'ネコ'),
  (1, 'animal', 'rabbit', 'Rabbit', 'ウサギ', 'ウサギ'),
  (1, 'animal', 'tiger', 'Tiger', 'トラ', 'トラ'),
  (1, 'animal', 'wolf', 'Wolf', 'オオカミ', 'オオカミ'),
  (1, 'animal', 'bear', 'Bear', 'クマ', 'クマ'),
  (1, 'animal', 'penguin', 'Penguin', 'ペンギン', 'ペンギン'),
  (1, 'animal', 'owl', 'Owl', 'フクロウ', 'フクロウ'),
  (1, 'animal', 'dog', 'Dog', 'イヌ', 'イヌ'),
  (1, 'animal', 'lion', 'Lion', 'ライオン', 'ライオン'),
  (1, 'animal', 'koala', 'Koala', 'コアラ', 'コアラ'),
  (1, 'animal', 'deer', 'Deer', 'シカ', 'シカ'),
  (1, 'animal', 'horse', 'Horse', 'ウマ', 'ウマ'),
  (1, 'animal', 'monkey', 'Monkey', 'サル', 'サル'),
  (1, 'animal', 'elephant', 'Elephant', 'ゾウ', 'ゾウ'),
  (1, 'animal', 'giraffe', 'Giraffe', 'キリン', 'キリン'),
  (1, 'animal', 'zebra', 'Zebra', 'シマウマ', 'シマウマ'),
  (1, 'animal', 'dolphin', 'Dolphin', 'イルカ', 'イルカ'),
  (1, 'animal', 'whale', 'Whale', 'クジラ', 'クジラ'),
  (1, 'animal', 'seal', 'Seal', 'アザラシ', 'アザラシ'),
  (1, 'animal', 'otter', 'Otter', 'カワウソ', 'カワウソ'),
  (1, 'animal', 'squirrel', 'Squirrel', 'リス', 'リス'),
  (1, 'animal', 'raccoon', 'Raccoon', 'アライグマ', 'アライグマ'),
  (1, 'animal', 'hedgehog', 'Hedgehog', 'ハリネズミ', 'ハリネズミ'),
  (1, 'animal', 'hamster', 'Hamster', 'ハムスター', 'ハムスター'),
  (1, 'animal', 'turtle', 'Turtle', 'カメ', 'カメ'),
  (1, 'animal', 'eagle', 'Eagle', 'ワシ', 'ワシ'),
  (1, 'animal', 'sparrow', 'Sparrow', 'スズメ', 'スズメ'),
  (1, 'animal', 'falcon', 'Falcon', 'ハヤブサ', 'ハヤブサ'),
  (1, 'animal', 'hawk', 'Hawk', 'タカ', 'タカ'),
  (1, 'animal', 'duck', 'Duck', 'アヒル', 'アヒル'),
  (1, 'animal', 'swan', 'Swan', 'ハクチョウ', 'ハクチョウ'),
  (1, 'animal', 'parrot', 'Parrot', 'オウム', 'オウム'),
  (1, 'animal', 'peacock', 'Peacock', 'クジャク', 'クジャク'),
  (1, 'animal', 'flamingo', 'Flamingo', 'フラミンゴ', 'フラミンゴ'),
  (1, 'animal', 'toucan', 'Toucan', 'オオハシ', 'オオハシ'),
  (1, 'animal', 'robin', 'Robin', 'コマドリ', 'コマドリ'),
  (1, 'animal', 'crane', 'Crane', 'ツル', 'ツル'),
  (1, 'animal', 'kangaroo', 'Kangaroo', 'カンガルー', 'カンガルー'),
  (1, 'animal', 'alpaca', 'Alpaca', 'アルパカ', 'アルパカ'),
  (1, 'animal', 'sheep', 'Sheep', 'ヒツジ', 'ヒツジ'),
  (1, 'animal', 'goat', 'Goat', 'ヤギ', 'ヤギ'),
  (1, 'animal', 'cow', 'Cow', 'ウシ', 'ウシ'),
  (1, 'animal', 'cheetah', 'Cheetah', 'チーター', 'チーター'),
  (1, 'animal', 'leopard', 'Leopard', 'ヒョウ', 'ヒョウ'),
  (1, 'animal', 'redpanda', 'RedPanda', 'レッサーパンダ', 'レッサーパンダ'),
  (1, 'animal', 'sloth', 'Sloth', 'ナマケモノ', 'ナマケモノ'),
  (1, 'animal', 'chipmunk', 'Chipmunk', 'シマリス', 'シマリス'),
  (1, 'role', 'fighter', 'Fighter', '戦士', '戦士'),
  (1, 'role', 'explorer', 'Explorer', '探検家', '探検家'),
  (1, 'role', 'adventurer', 'Adventurer', '冒険者', '冒険者'),
  (1, 'role', 'hero', 'Hero', '英雄', '英雄'),
  (1, 'role', 'knight', 'Knight', '騎士', '騎士'),
  (1, 'role', 'wizard', 'Wizard', '魔法使い', '魔法使い'),
  (1, 'role', 'ranger', 'Ranger', 'レンジャー', 'レンジャー'),
  (1, 'role', 'ninja', 'Ninja', '忍者', '忍者'),
  (1, 'role', 'champion', 'Champion', '王者', '王者'),
  (1, 'role', 'guardian', 'Guardian', '守護者', '守護者'),
  (1, 'role', 'hunter', 'Hunter', 'ハンター', 'ハンター'),
  (1, 'role', 'pilot', 'Pilot', 'パイロット', 'パイロット'),
  (1, 'role', 'sailor', 'Sailor', '船乗り', '船乗り'),
  (1, 'role', 'captain', 'Captain', '隊長', '隊長'),
  (1, 'role', 'scout', 'Scout', '偵察隊員', '偵察隊員'),
  (1, 'role', 'runner', 'Runner', 'ランナー', 'ランナー'),
  (1, 'role', 'rider', 'Rider', 'ライダー', 'ライダー'),
  (1, 'role', 'dancer', 'Dancer', 'ダンサー', 'ダンサー'),
  (1, 'role', 'singer', 'Singer', '歌手', '歌手'),
  (1, 'role', 'artist', 'Artist', '芸術家', '芸術家'),
  (1, 'role', 'cook', 'Cook', '料理人', '料理人'),
  (1, 'role', 'baker', 'Baker', 'パン職人', 'パン職人'),
  (1, 'role', 'farmer', 'Farmer', '農家', '農家'),
  (1, 'role', 'builder', 'Builder', '建設職人', '建設職人'),
  (1, 'role', 'diver', 'Diver', 'ダイバー', 'ダイバー'),
  (1, 'role', 'skater', 'Skater', 'スケーター', 'スケーター'),
  (1, 'role', 'driver', 'Driver', '運転手', '運転手'),
  (1, 'role', 'archer', 'Archer', '弓使い', '弓使い'),
  (1, 'role', 'climber', 'Climber', '登山家', '登山家'),
  (1, 'role', 'surfer', 'Surfer', 'サーファー', 'サーファー'),
  (1, 'role', 'king', 'King', '王', '王'),
  (1, 'role', 'queen', 'Queen', '女王', '女王'),
  (1, 'role', 'prince', 'Prince', '王子', '王子'),
  (1, 'role', 'princess', 'Princess', '王女', '王女'),
  (1, 'role', 'samurai', 'Samurai', '侍', '侍'),
  (1, 'role', 'mage', 'Mage', '魔術師', '魔術師'),
  (1, 'role', 'master', 'Master', '達人', '達人'),
  (1, 'role', 'legend', 'Legend', '伝説', '伝説'),
  (1, 'role', 'keeper', 'Keeper', '番人', '番人'),
  (1, 'role', 'traveler', 'Traveler', '旅人', '旅人'),
  (1, 'role', 'voyager', 'Voyager', '航海者', '航海者'),
  (1, 'role', 'dreamer', 'Dreamer', '夢見る人', '夢見る人'),
  (1, 'role', 'creator', 'Creator', '創造者', '創造者'),
  (1, 'role', 'painter', 'Painter', '画家', '画家'),
  (1, 'role', 'musician', 'Musician', '音楽家', '音楽家'),
  (1, 'role', 'magician', 'Magician', '手品師', '手品師'),
  (1, 'role', 'acrobat', 'Acrobat', '曲芸師', '曲芸師'),
  (1, 'role', 'jumper', 'Jumper', 'ジャンパー', 'ジャンパー'),
  (1, 'role', 'racer', 'Racer', 'レーサー', 'レーサー'),
  (1, 'role', 'ace', 'Ace', 'エース', 'エース');

insert into app_private.prohibited_name_pairs (version, adjective_id, animal_id) values
  (1, 'black', 'monkey'), (1, 'white', 'monkey');

alter table app_private.accounts
  add column dictionary_version integer,
  add column adjective_id text,
  add column animal_id text,
  add column role_id text,
  add column name_number integer check (name_number between 0 and 999),
  add column name_ja text,
  add column adjective_category app_private.name_category generated always as ('adjective') stored,
  add column animal_category app_private.name_category generated always as ('animal') stored,
  add column role_category app_private.name_category generated always as ('role') stored,
  add foreign key (dictionary_version, adjective_category, adjective_id) references app_private.name_words,
  add foreign key (dictionary_version, animal_category, animal_id) references app_private.name_words,
  add foreign key (dictionary_version, role_category, role_id) references app_private.name_words,
  add check (
    (dictionary_version is null and num_nonnulls(adjective_id, animal_id, role_id, name_number, name_ja) = 0)
    or (dictionary_version is not null and registered_at is not null
      and num_nonnulls(adjective_id, animal_id, name_number, name_ja) = 4)
  );

create table app_private.name_candidates (
  account_id uuid primary key references app_private.accounts,
  id uuid not null unique default gen_random_uuid(),
  auth_user_id uuid not null references app_private.auth_bindings on delete cascade,
  binding_generation integer not null check (binding_generation > 0),
  version integer not null,
  adjective_id text not null,
  animal_id text not null,
  role_id text,
  name_number integer not null check (name_number between 0 and 999),
  expires_at timestamptz not null,
  adjective_category app_private.name_category generated always as ('adjective') stored,
  animal_category app_private.name_category generated always as ('animal') stored,
  role_category app_private.name_category generated always as ('role') stored,
  foreign key (version, adjective_category, adjective_id) references app_private.name_words,
  foreign key (version, animal_category, animal_id) references app_private.name_words,
  foreign key (version, role_category, role_id) references app_private.name_words
);
create index name_candidates_expiry_idx on app_private.name_candidates(expires_at);

alter table app_private.name_words enable row level security;
alter table app_private.prohibited_name_pairs enable row level security;
alter table app_private.name_candidates enable row level security;
create policy dictionary_read on app_private.name_words for select to app_rpc using (true);
create policy prohibited_pairs_read on app_private.prohibited_name_pairs for select to app_rpc using (true);
create policy app_rpc_access on app_private.name_candidates to app_rpc using (true) with check (true);
grant select on app_private.name_words, app_private.prohibited_name_pairs to app_rpc;
grant select, insert, update, delete on app_private.name_candidates to app_rpc;

create function app_private.rpc_generation(value jsonb) returns integer
language sql immutable set search_path = ''
as $$
  select case when jsonb_typeof(value) = 'number' and value::text collate "C" ~ '^[1-9][0-9]{0,9}$'
    then case when (value::text)::bigint <= 2147483647 then (value::text)::integer end
  end
$$;

create function app_private.rpc_result(reason api.reason_code) returns jsonb
language sql immutable set search_path = ''
return jsonb_build_object('reason', reason);

create function app_private.no_store() returns void
language sql volatile set search_path = ''
as $$ select set_config('response.headers', '[{"Cache-Control":"no-store"}]', true) $$;

create function app_private.lock_actor(expected_generation integer, require_registered boolean)
returns table (reason api.reason_code, auth_user_id uuid, account_id uuid, binding_generation integer, participation_generation integer)
language plpgsql volatile set search_path = ''
as $$
begin
  perform app_private.lock_bindings(array[app_private.anonymous_auth_user()]);
  return query select * from app_private.current_actor(expected_generation, require_registered);
end;
$$;

create function app_private.actor_name(actor_id uuid) returns jsonb
language sql stable set search_path = ''
as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'registered', a.registered_at is not null, 'publicUserId', a.public_user_id,
    'nameJa', a.name_ja, 'version', a.dictionary_version))
  from app_private.accounts a where a.id = actor_id
$$;

create function app_private.bootstrap_profile(actor_id uuid, current_binding integer) returns jsonb
language sql stable set search_path = ''
as $$
  select app_private.actor_name(actor_id) || jsonb_build_object(
    'bindingGeneration', current_binding, 'participationGeneration', participation_generation)
  from app_private.accounts where id = actor_id
$$;

create function api.bootstrap() returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  subject_id uuid := app_private.anonymous_auth_user();
  binding app_private.auth_bindings;
begin
  perform app_private.no_store();
  if subject_id is null then
    return app_private.rpc_result('auth_required');
  end if;

  select * into binding from app_private.auth_bindings where auth_user_id = subject_id for update;
  if not found then
    -- A binding row does not exist to lock on the first call.
    perform pg_advisory_xact_lock(hashtextextended(subject_id::text, 172493));
    select * into binding from app_private.auth_bindings where auth_user_id = subject_id for update;
    if not found then
      insert into app_private.accounts default values returning id into binding.account_id;
      insert into app_private.auth_bindings (auth_user_id, account_id)
      values (subject_id, binding.account_id) returning * into binding;
    end if;
  end if;
  return app_private.rpc_result('ok') || app_private.bootstrap_profile(binding.account_id,binding.generation);
exception
  when foreign_key_violation then return app_private.rpc_result('auth_required');
  when others then return app_private.rpc_result('internal_error');
end;
$$;

create function api.name_dictionary() returns jsonb
language sql stable security definer set search_path = ''
as $$
  select jsonb_build_object('version', app_private.name_dictionary_version(),
    'words', (select jsonb_agg(jsonb_build_object('category', category, 'id', id, 'word', word,
        'ja', ja, 'connectedJa', connected_ja) order by category, id)
      from app_private.name_words where version = app_private.name_dictionary_version()),
    'prohibitedPairs', (select jsonb_agg(jsonb_build_object('adjectiveId', adjective_id, 'animalId', animal_id)
        order by adjective_id, animal_id)
      from app_private.prohibited_name_pairs where version = app_private.name_dictionary_version()))
$$;

create function app_private.name_stems(ver integer, adjective text, animal text, role_word text)
returns table (english text, japanese text)
language sql stable set search_path = ''
as $$
  select a.word || b.word || coalesce(c.word, ''), a.connected_ja || b.ja || coalesce(c.ja, '')
  from app_private.name_words a
  join app_private.name_words b on b.version = a.version and b.category = 'animal' and b.id = animal
  left join app_private.name_words c on c.version = a.version and c.category = 'role' and c.id = role_word
  where a.version = ver and a.category = 'adjective' and a.id = adjective
    and (role_word is null or c.id is not null)
$$;

create function app_private.prohibited_name(ver integer, adjective text, animal text) returns boolean
language sql stable set search_path = ''
as $$
  select exists (select from app_private.prohibited_name_pairs
    where version = ver and adjective_id = adjective and animal_id = animal)
$$;

create function app_private.make_name_candidate(
  expected_generation integer, ver integer, adjective text, animal text, role_word text,
  first_number integer default null, observed_at timestamptz default null
) returns jsonb
language plpgsql volatile set search_path = ''
as $$
declare
  actor record;
  stems record;
  chosen integer;
  candidate app_private.name_candidates;
  decision api.reason_code;
  at_time timestamptz;
begin
  select * into actor from app_private.lock_actor(expected_generation, false);
  if actor.reason <> 'ok' then return app_private.rpc_result(actor.reason); end if;
  perform app_private.lock_accounts(array[actor.account_id]);
  if exists (select from app_private.accounts where id = actor.account_id and registered_at is not null) then
    return app_private.rpc_result('stale_state') || app_private.actor_name(actor.account_id);
  end if;

  at_time := coalesce(observed_at, clock_timestamp());
  decision := app_private.take_rate_limit('name_candidate', actor.auth_user_id, actor.account_id, at_time);
  if decision <> 'ok' then return app_private.rpc_result(decision); end if;
  delete from app_private.name_candidates where account_id = actor.account_id;
  if ver is distinct from app_private.name_dictionary_version() then return app_private.rpc_result('stale_state'); end if;
  select * into stems from app_private.name_stems(ver, adjective, animal, role_word);
  if not found then return app_private.rpc_result('invalid_input'); end if;
  if app_private.prohibited_name(ver, adjective, animal) then return app_private.rpc_result('forbidden'); end if;

  select n into chosen from generate_series(0, 999) n
  where (stems.english || lpad(n::text, 3, '0')) not in (
    select a.public_user_id from app_private.accounts a
    where a.public_user_id >= stems.english || '000' and a.public_user_id <= stems.english || '999'
  )
  order by case when first_number is not null then (n + 1000 - first_number) % 1000 end, random()
  limit 1;
  if chosen is null then return app_private.rpc_result('full'); end if;

  insert into app_private.name_candidates
    (account_id, auth_user_id, binding_generation, version, adjective_id, animal_id, role_id, name_number, expires_at)
  values (actor.account_id, actor.auth_user_id, expected_generation, ver, adjective, animal, role_word,
    chosen, at_time + interval '10 minutes')
  returning * into candidate;
  return app_private.rpc_result('ok') || jsonb_build_object(
    'candidateId', candidate.id, 'version', ver, 'adjectiveId', adjective, 'animalId', animal, 'roleId', role_word,
    'number', lpad(chosen::text, 3, '0'), 'publicUserId', stems.english || lpad(chosen::text, 3, '0'),
    'nameJa', stems.japanese || lpad(chosen::text, 3, '0'), 'expiresAt', candidate.expires_at);
end;
$$;

create function api.preview_name(payload jsonb) returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  generation integer := app_private.rpc_generation(payload->'bindingGeneration');
  ver integer := app_private.rpc_generation(payload->'version');
begin
  perform app_private.no_store();
  if not app_private.rpc_payload(payload, 512, array['bindingGeneration','version','adjectiveId','animalId','roleId'])
    or generation is null or ver is null
    or jsonb_typeof(payload->'adjectiveId') is distinct from 'string'
    or jsonb_typeof(payload->'animalId') is distinct from 'string'
    or coalesce(jsonb_typeof(payload->'roleId'), 'null') not in ('string','null') then
    return app_private.rpc_result('invalid_input');
  end if;
  return app_private.make_name_candidate(generation, ver, payload->>'adjectiveId', payload->>'animalId', payload->>'roleId');
exception when others then return app_private.rpc_result('internal_error');
end;
$$;

create function app_private.finish_name_registration(
  expected_generation integer, candidate_id uuid, command_id uuid, observed_at timestamptz default null
) returns jsonb
language plpgsql volatile set search_path = ''
as $$
declare
  actor record;
  receipt record;
  candidate app_private.name_candidates;
  stems record;
  at_time timestamptz;
begin
  select * into actor from app_private.lock_actor(expected_generation, false);
  if actor.reason <> 'ok' then return app_private.rpc_result(actor.reason); end if;
  perform app_private.lock_accounts(array[actor.account_id]);
  at_time := coalesce(observed_at, clock_timestamp());

  select * into receipt from app_private.find_command_receipt(actor.account_id, actor.auth_user_id,
    expected_generation, command_id, 'register_name', candidate_id);
  if receipt.reason = 'ok' then return app_private.rpc_result('ok') || app_private.actor_name(actor.account_id); end if;
  if receipt.reason <> 'not_found' then return app_private.rpc_result(receipt.reason); end if;
  if exists (select from app_private.accounts where id = actor.account_id and registered_at is not null) then
    return app_private.rpc_result('stale_state') || app_private.actor_name(actor.account_id);
  end if;

  select * into candidate from app_private.name_candidates c where c.account_id = actor.account_id
    and c.id = candidate_id and c.auth_user_id = actor.auth_user_id and c.binding_generation = expected_generation;
  if not found then return app_private.rpc_result('not_found'); end if;
  if not app_private.before_deadline(at_time, candidate.expires_at) then return app_private.rpc_result('expired'); end if;
  if candidate.version <> app_private.name_dictionary_version() then return app_private.rpc_result('stale_state'); end if;
  if app_private.prohibited_name(candidate.version, candidate.adjective_id, candidate.animal_id) then
    return app_private.rpc_result('forbidden');
  end if;
  select * into strict stems from app_private.name_stems(candidate.version, candidate.adjective_id, candidate.animal_id, candidate.role_id);

  begin
    update app_private.accounts set
      registered_at = at_time, dictionary_version = candidate.version, adjective_id = candidate.adjective_id,
      animal_id = candidate.animal_id, role_id = candidate.role_id, name_number = candidate.name_number,
      public_user_id = stems.english || lpad(candidate.name_number::text, 3, '0'),
      name_ja = stems.japanese || lpad(candidate.name_number::text, 3, '0')
    where id = actor.account_id;
  exception when unique_violation then
    delete from app_private.name_candidates where account_id = actor.account_id;
    return app_private.rpc_result('operation_conflict');
  end;
  delete from app_private.name_candidates where account_id = actor.account_id;
  insert into app_private.command_receipts
    (account_id, operation_id, auth_user_id, binding_generation, operation_kind, target_id, accepted_at)
  values (actor.account_id, command_id, actor.auth_user_id, expected_generation, 'register_name', candidate_id, at_time);
  return app_private.rpc_result('ok') || app_private.actor_name(actor.account_id);
end;
$$;

create function api.register_name(payload jsonb) returns jsonb
language plpgsql volatile security definer set search_path = ''
as $$
declare
  generation integer := app_private.rpc_generation(payload->'bindingGeneration');
  candidate uuid := app_private.rpc_uuid(payload->>'candidateId');
  operation uuid := app_private.rpc_uuid(payload->>'operationId');
begin
  perform app_private.no_store();
  if not app_private.rpc_payload(payload, 512, array['bindingGeneration','candidateId','operationId','confirmed'])
    or generation is null or candidate is null or operation is null
    or payload->'confirmed' is distinct from 'true'::jsonb then
    return app_private.rpc_result('invalid_input');
  end if;
  return app_private.finish_name_registration(generation, candidate, operation);
exception when others then return app_private.rpc_result('internal_error');
end;
$$;

grant execute on function app_private.name_dictionary_version(), app_private.rpc_generation(jsonb),
  app_private.rpc_result(api.reason_code), app_private.no_store(), app_private.lock_actor(integer, boolean),
  app_private.actor_name(uuid), app_private.bootstrap_profile(uuid,integer), app_private.name_stems(integer,text,text,text),
  app_private.prohibited_name(integer,text,text),
  app_private.make_name_candidate(integer,integer,text,text,text,integer,timestamptz),
  app_private.finish_name_registration(integer,uuid,uuid,timestamptz) to app_rpc;

grant execute on function api.name_dictionary() to anon, authenticated;
grant execute on function api.bootstrap(), api.preview_name(jsonb), api.register_name(jsonb) to authenticated;

grant create on schema api to app_rpc;
alter function api.bootstrap() owner to app_rpc;
alter function api.name_dictionary() owner to app_rpc;
alter function api.preview_name(jsonb) owner to app_rpc;
alter function api.register_name(jsonb) owner to app_rpc;
revoke create on schema api from app_rpc;
