-- Moira:Desk schema for Supabase (Postgres)
--
-- A trimmed Moira:Rundown schema for an editorial desk that hands playout to
-- Cuez: no staff list, editor role, rundown lock or comms, plus columns that
-- record each newsroom's Cuez target and each story's Cuez item.
--
-- Run this in a Supabase project of its own (the one hosting the send-to-cuez
-- function), not in an existing Moira:Rundown project: the table names match,
-- and the column sets don't.
--
-- Every statement is idempotent, so it's safe to run again after an update.
--
-- ACCESS MODEL: newsroom join codes.
--   * Each browser signs in anonymously (Supabase gives it a hidden user id).
--   * A newsroom has a join code. Entering it calls join_newsroom(), which
--     records that user as a member of that newsroom.
--   * Row Level Security lets members read their own newsrooms only.
--     Non-members see nothing, so the project URL and anon key are safe to
--     publish in the page.
--   * Members can't write story rows or the running order directly. Every
--     change goes through a function below that checks membership and keeps
--     the safeguards on the server: revisions, who holds a lock, and Cuez send
--     state (written only by the send-to-cuez function). A modified page can
--     do no more than the real one.
--   * Newsrooms, codes and Cuez targets are managed by admins (admin.html or
--     the SQL Editor; see the ADMIN section at the bottom). Nothing a student
--     can call creates, lists or changes them.

create extension if not exists pgcrypto;

-- ==========================================================================
-- Tables
-- ==========================================================================

create table if not exists bulletins (
  id                  text primary key,              -- sanitized room id, e.g. 'bulletin-primary'
  order_ids           jsonb not null default '[]',   -- ordered story ids, includes 'marker-line'
  formats             jsonb not null default '["READ","WRAP","CLIP","OOV","ULAY","OOV/CLIP","ULAY/CLIP","OVO","LIVE"]',
  target_duration     integer,                       -- seconds; null = no target
  cuez_episode_id     text,                          -- Cuez episode this newsroom sends to
  cuez_episode_title  text,
  cuez_part_uid       text,                          -- part within that episode
  cuez_part_title     text,
  ep_alert_text       text,
  ep_alert_at         timestamptz,
  cuez_sending_at     timestamptz,                   -- set while a send is in progress
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now()
);

create table if not exists stories (
  id                 uuid primary key default gen_random_uuid(),
  bulletin_id        text not null references bulletins(id) on delete cascade,
  slug               text not null default '',
  script             text not null default '',
  format             text not null default '',
  presenter          text not null default '',      -- free-text names
  reporter           text not null default '',
  duration           integer not null default 0,
  completed          text,                          -- null | 'needs-checking' | 'checked-ok' | 'checked-needs-work'
  is_floated         boolean not null default false,
  type               text,                          -- null | 'segment'
  locked_by_session  text,
  locked_by_name     text,
  locked_at          bigint,
  rev                integer not null default 1,
  cuez_item_uid      text,                          -- set once the story is in Cuez
  cuez_sent_at       timestamptz,
  cuez_sent_rev      integer                        -- rev that was sent; rev > this = changed since
);
create index if not exists stories_bulletin_id_idx on stories(bulletin_id);

-- Added after the first release, hence the alters.
alter table bulletins add column if not exists name text;
alter table bulletins add column if not exists cuez_read_speed integer;   -- wpm Cuez times the prompter at
alter table stories   add column if not exists cuez_item_number text;     -- Cuez's item number, as of the last send
-- Recorded just before each send writes to Cuez, so a retry after an uncertain
-- outcome can find the item instead of creating a duplicate.
alter table stories   add column if not exists cuez_pending_uid text;
alter table stories   add column if not exists cuez_pending_at  timestamptz;
alter table stories   add column if not exists cuez_pending_rev integer;
alter table stories   add column if not exists cuez_pending_plan jsonb;  -- exactly what an unconfirmed send wrote, so a retry repeats it
-- The signed-in user holding the lock. locked_by_session is only the browser/tab
-- label the page shows; this is what the server checks.
alter table stories   add column if not exists locked_by_user uuid;

-- Deleted stories, kept server-side for a day so Undo restores the real row
-- (Cuez link included) rather than whatever a browser sends back.
create table if not exists deleted_stories (
  id           uuid primary key,
  bulletin_id  text not null references bulletins(id) on delete cascade,
  row_data     jsonb not null,
  deleted_at   timestamptz not null default now()
);

-- News conference: each newsroom has a current conference (a fresh one each
-- session, started from admin) with its pitches, and a producer who runs it.
-- The producer is whichever browser claimed the role; only they can pick or
-- spike pitches and, once claimed, send to Cuez. Starting a new conference
-- frees the role.
alter table bulletins add column if not exists producer_user          uuid;
alter table bulletins add column if not exists producer_name          text;
alter table bulletins add column if not exists producer_since         timestamptz;
alter table bulletins add column if not exists conference_id          uuid;
alter table bulletins add column if not exists conference_started_at  timestamptz;

create table if not exists pitches (
  id             uuid primary key default gen_random_uuid(),
  bulletin_id    text not null references bulletins(id) on delete cascade,
  conference_id  uuid not null,
  slug           text not null,
  angle          text not null default '',
  format         text not null default '',
  pitched_by     text not null default '',
  created_by     uuid,
  status         text not null default 'pitched',   -- 'pitched' | 'picked' | 'spiked'
  spike_reason   text,
  ep_note        text,                             -- the EP's comment, from admin
  story_id       uuid,                             -- the story it became, once picked
  position       integer not null default 0,
  created_at     timestamptz not null default now(),
  decided_at     timestamptz
);
create index if not exists pitches_conference_idx on pitches(bulletin_id, conference_id, position);

-- Pitches dropped in from the PA wire keep a source marker and the story link;
-- picking one carries the link to the story (shown with the brief, never in the script).
alter table pitches add column if not exists source     text;   -- 'pa' or null
alter table pitches add column if not exists source_url text;
alter table pitches drop constraint if exists pitches_source_check;
alter table pitches add constraint pitches_source_check check (source is null or source in ('pa', 'bbc', 'men'));
alter table pitches drop constraint if exists pitches_source_url_check;
alter table pitches add constraint pitches_source_url_check
  check (source_url is null or (source_url ~* '^https?://[^[:space:]]+$' and length(source_url) <= 2000));
-- Follow-up pitches (BBC News / MEN): what the page says about itself, never its
-- story text, and the three questions answered before picking. The pitch's
-- own angle starts as the outlet's headline and becomes the story's brief.
alter table pitches add column if not exists source_title        text;
alter table pitches add column if not exists source_description  text;
alter table pitches add column if not exists source_published_at timestamptz;
alter table pitches add column if not exists source_modified_at  timestamptz;
alter table pitches add column if not exists follow_when         text;
alter table pitches add column if not exists follow_origin       text;
alter table pitches add column if not exists follow_angle        text;
-- How each pitch was sourced, for the source mix on the EP wall and report:
-- 'wire' (PA), 'follow' (BBC/MEN follow-up) or 'original' (everything else).
alter table pitches add column if not exists source_type text
  generated always as (case when source = 'pa' then 'wire'
                            when source in ('bbc', 'men') then 'follow'
                            else 'original' end) stored;

-- A story picked from conference keeps its pitch, shown in the editor and
-- never sent to Cuez.
alter table stories add column if not exists brief       text;
alter table stories add column if not exists pitched_by  text;
alter table stories add column if not exists pitch_id    uuid;
alter table stories add column if not exists source_url  text;
alter table stories drop constraint if exists stories_source_url_check;
alter table stories add constraint stories_source_url_check
  check (source_url is null or (source_url ~* '^https?://[^[:space:]]+$' and length(source_url) <= 2000));
-- The script a story started with when picked (the follow-up note), so an
-- untouched follow-up story can still be dropped back to the pitches.
alter table stories add column if not exists script_seed text;

-- One join code per newsroom, stored only as a hash.
create table if not exists newsroom_codes (
  bulletin_id  text primary key references bulletins(id) on delete cascade,
  code_hash    text not null unique,
  updated_at   timestamptz not null default now()
);

-- Optional second student join code, retrievable by assigned staff only.
-- Never return this table through the public API or Realtime.
create table if not exists tutor_join_codes (
  bulletin_id text primary key references bulletins(id) on delete cascade,
  join_code text not null,
  code_hash text not null unique,
  updated_at timestamptz not null default now()
);
alter table tutor_join_codes enable row level security;
revoke all on tutor_join_codes from public, anon, authenticated;

-- Which (anonymous) users belong to which newsrooms.
create table if not exists newsroom_members (
  user_id      uuid not null,
  bulletin_id  text not null references bulletins(id) on delete cascade,
  joined_at    timestamptz not null default now(),
  primary key (user_id, bulletin_id)
);

-- Wrong-code attempts, for rate limiting guesses.
create table if not exists join_attempts (
  user_id  uuid not null,
  at       timestamptz not null default now()
);
create index if not exists join_attempts_user_idx on join_attempts(user_id, at);
create index if not exists join_attempts_at_idx   on join_attempts(at);

-- ==========================================================================
-- Row Level Security: members only
-- ==========================================================================

-- Security definer so policies can check membership without recursing.
create or replace function is_member(p_bulletin_id text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from newsroom_members m
    where m.user_id = auth.uid() and m.bulletin_id = p_bulletin_id
  );
$$;

alter table bulletins        enable row level security;
alter table stories          enable row level security;
alter table newsroom_codes   enable row level security;
alter table newsroom_members enable row level security;
alter table join_attempts    enable row level security;
alter table deleted_stories  enable row level security;
alter table pitches          enable row level security;

-- Remove the old open policies from the first release.
drop policy if exists open_all on bulletins;
drop policy if exists open_all on stories;
drop policy if exists members_read   on bulletins;
drop policy if exists members_update on bulletins;
drop policy if exists members_all    on stories;
drop policy if exists own_rows       on newsroom_members;
drop policy if exists members_read   on stories;
drop policy if exists members_read   on pitches;

-- Bulletins: members can read theirs, and change formats and target duration
-- (see the grant below). Nobody can create or delete them from the browser.
create policy members_read   on bulletins for select using (is_member(id));
create policy members_update on bulletins for update using (is_member(id)) with check (is_member(id));
-- Stories: members can read theirs. All writes go through the functions below.
create policy members_read   on stories for select using (is_member(bulletin_id));
-- Pitches: members can read their newsroom's. All writes go through functions.
create policy members_read   on pitches for select using (is_member(bulletin_id));
-- Memberships: you can see your own; rows are only added by join_newsroom().
create policy own_rows       on newsroom_members for select using (user_id = auth.uid());
-- newsroom_codes, join_attempts and deleted_stories have no policies: unreadable from the browser.

revoke all on bulletins, stories, newsroom_codes, newsroom_members, join_attempts, deleted_stories, pitches from anon, authenticated;
grant select                         on bulletins        to authenticated;
-- Directly, members may only change formats and target duration. The running
-- order changes through create/delete/restore/move_story; the Cuez target and
-- send state are staff-only (see set_cuez_target).
grant update (formats, target_duration, updated_at) on bulletins to authenticated;
grant select                         on stories          to authenticated;
grant select                         on newsroom_members to authenticated;
grant select                         on pitches          to authenticated;

-- ==========================================================================
-- Realtime
-- ==========================================================================

do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'bulletins'
  ) then
    alter publication supabase_realtime add table bulletins;
  end if;
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'stories'
  ) then
    alter publication supabase_realtime add table stories;
  end if;
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'pitches'
  ) then
    alter publication supabase_realtime add table pitches;
  end if;
end $$;

-- ==========================================================================
-- RPC functions
-- ==========================================================================

-- The story functions run as the table owner (members have no direct write
-- access), so each one checks membership itself before doing anything.

-- Rooms are no longer created from the browser (see create_newsroom).
drop function if exists seed_bulletin(text, text, uuid);

-- Normalises a code (case, spaces and dashes ignored) and hashes it.
create or replace function code_hash(p_code text)
returns text language sql immutable as $$
  select encode(sha256(convert_to(regexp_replace(upper(coalesce(p_code, '')), '[^A-Z0-9]', '', 'g'), 'UTF8')), 'hex');
$$;

-- Newsrooms this browser has joined.
create or replace function my_newsrooms()
returns table (newsroom_id text, newsroom_name text)
language sql stable set search_path = public as $$
  select b.id, coalesce(b.name, b.id) from bulletins b
  where is_member(b.id)
  order by coalesce(b.name, b.id);
$$;

-- Join a newsroom by code. Returns the newsroom, or no rows if the code is
-- wrong. Wrong guesses are limited two ways:
--   * per browser: 8 in 10 minutes locks that anonymous user out for a while
--   * overall: if wrong guesses across everyone pass 300 in 10 minutes, joining
--     pauses for everyone. That stops someone cycling through fresh anonymous
--     identities. A class making typos won't get near it; existing members are
--     unaffected, as they don't need to join.
-- The checks and the recording of a wrong guess happen under one lock, so
-- simultaneous requests can't all slip under a limit.
create or replace function join_newsroom(p_code text)
returns table (newsroom_id text, newsroom_name text)
language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_bid text;
begin
  if v_uid is null then
    raise exception 'Not signed in';
  end if;
  perform pg_advisory_xact_lock(hashtext('moira-desk:join_newsroom'));

  delete from join_attempts where at < now() - interval '1 day';
  if (select count(*) from join_attempts j where j.user_id = v_uid and j.at > now() - interval '10 minutes') >= 8 then
    raise exception 'Too many wrong codes. Wait ten minutes and try again.';
  end if;
  if (select count(*) from join_attempts j where j.at > now() - interval '10 minutes') >= 300 then
    raise exception 'Joining is paused for a few minutes because of too many wrong codes. Try again shortly.';
  end if;

  select c.bulletin_id into v_bid from newsroom_codes c where c.code_hash = code_hash(p_code);
  if v_bid is null then
    select c.bulletin_id into v_bid from tutor_join_codes c where c.code_hash = code_hash(p_code);
  end if;
  if v_bid is null then
    insert into join_attempts (user_id) values (v_uid);
    return;  -- no rows: not recognised (returning, not raising, keeps the attempt recorded)
  end if;

  insert into newsroom_members (user_id, bulletin_id) values (v_uid, v_bid) on conflict do nothing;
  delete from join_attempts j where j.user_id = v_uid;
  return query select b.id, coalesce(b.name, b.id) from bulletins b where b.id = v_bid;
end;
$$;

-- Earlier signatures that trusted the browser's clock or story data.
drop function if exists lock_story(uuid, text, text, bigint, bigint);
drop function if exists take_lock(uuid, text, text, bigint, bigint);
drop function if exists restore_story(text, uuid, jsonb, int);

-- Server time in milliseconds, and how long an unrefreshed lock lasts
-- (the page refreshes its lock every 20 seconds while the editor is open).
create or replace function now_ms()
returns bigint language sql volatile as $$
  select (extract(epoch from clock_timestamp()) * 1000)::bigint;
$$;
create or replace function lock_stale_ms()
returns bigint language sql immutable as $$ select 45000::bigint; $$;

-- A story the caller may change, locked for the rest of the transaction.
-- "Story missing" for non-members too, so it reveals nothing.
create or replace function member_story(p_story_id uuid)
returns stories language plpgsql security definer set search_path = public as $$
declare
  v stories;
begin
  select * into v from stories where id = p_story_id for update;
  if not found or not is_member(v.bulletin_id) then
    raise exception 'Story missing';
  end if;
  return v;
end;
$$;

-- True if someone else holds a live lock on the story.
create or replace function locked_by_other(v stories)
returns boolean language sql stable set search_path = public as $$
  select v.locked_by_session is not null
     and v.locked_at is not null
     and now_ms() - v.locked_at <= lock_stale_ms()
     and v.locked_by_user is distinct from auth.uid();
$$;

create or replace function check_story_values(p_completed text, p_type text)
returns void language plpgsql immutable as $$
begin
  if p_completed is not null and p_completed not in ('needs-checking', 'checked-ok', 'checked-needs-work') then
    raise exception 'Unknown status %.', p_completed;
  end if;
  if p_type is not null and p_type <> 'segment' then
    raise exception 'Unknown story type %.', p_type;
  end if;
end;
$$;

-- Insert a story and splice its id into order_ids just before 'marker-line'.
-- New stories always start at revision 1, unlocked and not sent.
create or replace function create_story(p_bulletin_id text, p_story_id uuid, p_story jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_order text[];
  v_marker_idx int;
  v_id_text text := p_story_id::text;
begin
  if not is_member(p_bulletin_id) then
    raise exception 'Bulletin missing';
  end if;
  select array(select jsonb_array_elements_text(order_ids)) into v_order
  from bulletins where id = p_bulletin_id for update;
  if v_order is null then
    raise exception 'Bulletin missing';
  end if;
  perform check_story_values(p_story->>'completed', p_story->>'type');

  insert into stories (id, bulletin_id, slug, script, format, presenter, reporter, duration, completed, is_floated, type, rev)
  values (
    p_story_id, p_bulletin_id,
    coalesce(p_story->>'slug', ''), coalesce(p_story->>'script', ''), coalesce(p_story->>'format', ''),
    coalesce(p_story->>'presenter', ''), coalesce(p_story->>'reporter', ''),
    coalesce((p_story->>'duration')::int, 0), p_story->>'completed',
    coalesce((p_story->>'is_floated')::boolean, false), p_story->>'type', 1
  );

  v_marker_idx := array_position(v_order, 'marker-line');
  if v_marker_idx is not null then
    v_order := v_order[1:v_marker_idx-1] || v_id_text || v_order[v_marker_idx:];
  else
    v_order := v_order || v_id_text || 'marker-line';
  end if;
  update bulletins set order_ids = to_jsonb(v_order), updated_at = now() where id = p_bulletin_id;
end;
$$;

-- Delete a story and remove its id from order_ids, keeping a server copy for a
-- day so it can be restored. (Its Cuez item, if any, stays in Cuez.)
create or replace function delete_story(p_bulletin_id text, p_story_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_order text[];
  v stories;
begin
  if not is_member(p_bulletin_id) then return; end if;
  select array(select jsonb_array_elements_text(order_ids)) into v_order
  from bulletins where id = p_bulletin_id for update;
  if v_order is null then return; end if;

  delete from deleted_stories where deleted_at < now() - interval '1 day';
  select * into v from stories where id = p_story_id and bulletin_id = p_bulletin_id for update;
  if found then
    insert into deleted_stories (id, bulletin_id, row_data) values (v.id, v.bulletin_id, to_jsonb(v))
    on conflict (id) do update set row_data = excluded.row_data, deleted_at = now();
    delete from stories where id = p_story_id;
  end if;
  v_order := array_remove(v_order, p_story_id::text);
  update bulletins set order_ids = to_jsonb(v_order), updated_at = now() where id = p_bulletin_id;
end;
$$;

-- Put a deleted story back at p_insert_at, exactly as the server kept it
-- (Cuez link included), unlocked.
create or replace function restore_story(p_bulletin_id text, p_story_id uuid, p_insert_at int)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_order text[];
  v_pos int;
  v_data jsonb;
begin
  if not is_member(p_bulletin_id) then
    raise exception 'Bulletin missing';
  end if;
  select array(select jsonb_array_elements_text(order_ids)) into v_order
  from bulletins where id = p_bulletin_id for update;
  if v_order is null then
    raise exception 'Bulletin missing';
  end if;
  select d.row_data into v_data from deleted_stories d
  where d.id = p_story_id and d.bulletin_id = p_bulletin_id for update;
  if v_data is null then
    raise exception 'That story can no longer be restored.';
  end if;

  insert into stories select (jsonb_populate_record(null::stories, v_data)).*;
  update stories set locked_by_session = null, locked_by_name = null, locked_at = null, locked_by_user = null
  where id = p_story_id;
  delete from deleted_stories where id = p_story_id;

  v_pos := least(p_insert_at, coalesce(array_length(v_order, 1), 0));
  if v_pos is null or v_pos < 0 then v_pos := 0; end if;
  v_order := array_remove(v_order, p_story_id::text);
  v_order := v_order[1:v_pos] || p_story_id::text || v_order[v_pos+1:];
  update bulletins set order_ids = to_jsonb(v_order), updated_at = now() where id = p_bulletin_id;
end;
$$;

-- Optimistic-concurrency save: applies only if p_expected_rev matches, otherwise
-- returns the server row for the conflict prompt. Absent keys keep their value.
-- The revision is the server's; a live lock held by someone else blocks it.
create or replace function save_story(p_story_id uuid, p_data jsonb, p_expected_rev int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_row stories;
begin
  v_row := member_story(p_story_id);
  if v_row.rev <> p_expected_rev then
    return jsonb_build_object('status', 'conflict', 'server', to_jsonb(v_row));
  end if;
  if locked_by_other(v_row) then
    raise exception '% is editing this story now. Copy your text somewhere safe, then try again when they''ve finished.', coalesce(v_row.locked_by_name, 'Someone else');
  end if;
  perform check_story_values(coalesce(p_data->>'completed', v_row.completed), coalesce(p_data->>'type', v_row.type));

  update stories set
    slug = coalesce(p_data->>'slug', slug),
    script = coalesce(p_data->>'script', script),
    format = coalesce(p_data->>'format', format),
    presenter = coalesce(p_data->>'presenter', presenter),
    reporter = coalesce(p_data->>'reporter', reporter),
    duration = coalesce((p_data->>'duration')::int, duration),
    completed = coalesce(p_data->>'completed', completed),
    is_floated = coalesce((p_data->>'is_floated')::boolean, is_floated),
    type = coalesce(p_data->>'type', type),
    rev = v_row.rev + 1,
    locked_by_session = null, locked_by_name = null, locked_at = null, locked_by_user = null
  where id = p_story_id;

  return jsonb_build_object('status', 'ok');
end;
$$;

-- Move a row in the running order, atomically: the bulletin row is locked,
-- so concurrent adds, deletes and moves can't overwrite each other.
-- p_before_id null (or not found) moves it to the end.
create or replace function move_story(p_bulletin_id text, p_story_id text, p_before_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_order text[];
  v_idx int;
begin
  if not is_member(p_bulletin_id) then
    raise exception 'Bulletin missing';
  end if;
  select array(select jsonb_array_elements_text(order_ids)) into v_order
  from bulletins where id = p_bulletin_id for update;
  if v_order is null then
    raise exception 'Bulletin missing';
  end if;
  if array_position(v_order, p_story_id) is null then
    raise exception 'That item is no longer in the running order.';
  end if;
  v_order := array_remove(v_order, p_story_id);
  v_idx := case when p_before_id is null then null else array_position(v_order, p_before_id) end;
  if v_idx is null then
    v_order := v_order || p_story_id;
  else
    v_order := v_order[1:v_idx - 1] || p_story_id || v_order[v_idx:];
  end if;
  update bulletins set order_ids = to_jsonb(v_order), updated_at = now() where id = p_bulletin_id;
  return to_jsonb(v_order);
end;
$$;

-- Take the lock if it's free or has gone stale. The server records who holds
-- it and when, by its own clock.
create or replace function lock_story(p_story_id uuid, p_session_id text, p_user_name text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_row stories;
begin
  v_row := member_story(p_story_id);
  -- Free, stale, or already this exact tab's. Another tab of the same browser
  -- uses take_lock ("Edit here") instead, so a second tab never steals silently.
  if v_row.locked_by_session is null
     or v_row.locked_at is null
     or now_ms() - v_row.locked_at > lock_stale_ms()
     or (v_row.locked_by_session = p_session_id and v_row.locked_by_user is not distinct from auth.uid()) then
    update stories set locked_by_session = left(p_session_id, 100), locked_by_name = left(p_user_name, 60),
                       locked_at = now_ms(), locked_by_user = auth.uid()
    where id = p_story_id;
  end if;
end;
$$;

-- Force-acquire a lock ("Edit here" / take over). Allowed if the lock is free,
-- stale, or held by this same signed-in browser (another tab, or a page
-- reloaded mid-edit). Otherwise raises.
create or replace function take_lock(p_story_id uuid, p_session_id text, p_user_name text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_row stories;
begin
  v_row := member_story(p_story_id);
  if locked_by_other(v_row) then
    raise exception 'Lock held by another session';
  end if;
  update stories set locked_by_session = left(p_session_id, 100), locked_by_name = left(p_user_name, 60),
                     locked_at = now_ms(), locked_by_user = auth.uid()
  where id = p_story_id;
end;
$$;

-- Heartbeat: only the holder can keep a lock alive. Returns false if it's gone.
create or replace function renew_lock(p_story_id uuid, p_session_id text)
returns boolean language plpgsql security definer set search_path = public as $$
declare
  v_row stories;
begin
  v_row := member_story(p_story_id);
  if v_row.locked_by_user is distinct from auth.uid() or v_row.locked_by_session is distinct from p_session_id then
    return false;
  end if;
  update stories set locked_at = now_ms() where id = p_story_id;
  return true;
end;
$$;

-- Release a lock: only the holder can.
create or replace function unlock_story(p_story_id uuid, p_session_id text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_row stories;
begin
  v_row := member_story(p_story_id);
  if v_row.locked_by_user is not distinct from auth.uid() and v_row.locked_by_session = p_session_id then
    update stories set locked_by_session = null, locked_by_name = null, locked_at = null, locked_by_user = null
    where id = p_story_id;
  end if;
end;
$$;

-- Save just the slug (inline edit) and release the lock.
create or replace function save_slug(p_story_id uuid, p_slug text, p_session_id text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_row stories;
begin
  v_row := member_story(p_story_id);
  if locked_by_other(v_row) then
    raise exception 'Lock mismatch';
  end if;
  update stories set slug = coalesce(p_slug, ''), rev = v_row.rev + 1,
    locked_by_session = null, locked_by_name = null, locked_at = null, locked_by_user = null
  where id = p_story_id;
end;
$$;

-- Row toggles that don't change the script, so they don't bump the revision
-- (someone editing the story isn't pushed into a conflict).
create or replace function set_story_status(p_story_id uuid, p_completed text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform member_story(p_story_id);
  perform check_story_values(p_completed, null);
  update stories set completed = p_completed where id = p_story_id;
end;
$$;

create or replace function set_story_floated(p_story_id uuid, p_floated boolean)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform member_story(p_story_id);
  update stories set is_floated = coalesce(p_floated, false) where id = p_story_id;
end;
$$;

-- "Mark as not sent": the one change members can make to Cuez send state, and
-- it can only clear it. Setting it is the send-to-cuez function's job.
create or replace function mark_story_not_sent(p_story_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform member_story(p_story_id);
  update stories set cuez_item_uid = null, cuez_sent_at = null, cuez_sent_rev = null, cuez_item_number = null,
                     cuez_pending_uid = null, cuez_pending_at = null, cuez_pending_rev = null, cuez_pending_plan = null
  where id = p_story_id;
end;
$$;

-- ==========================================================================
-- News conference
-- ==========================================================================

-- The newsroom's current conference, starting one if there isn't one yet.
create or replace function current_conference(p_bulletin_id text)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v uuid;
begin
  select conference_id into v from bulletins where id = p_bulletin_id for update;
  if v is null then
    v := gen_random_uuid();
    update bulletins set conference_id = v, conference_started_at = now() where id = p_bulletin_id;
  end if;
  return v;
end;
$$;

create or replace function require_producer(p_bulletin_id text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_user uuid;
begin
  if not is_member(p_bulletin_id) then
    raise exception 'Bulletin missing';
  end if;
  select producer_user into v_user from bulletins where id = p_bulletin_id;
  if v_user is null then
    raise exception 'Nobody is producer yet. Claim the role first.';
  end if;
  if v_user <> auth.uid() then
    raise exception 'Only the producer can do that.';
  end if;
end;
$$;

-- A pitch the caller may act on, locked for the rest of the transaction.
create or replace function member_pitch(p_pitch_id uuid)
returns pitches language plpgsql security definer set search_path = public as $$
declare
  v pitches;
begin
  select * into v from pitches where id = p_pitch_id for update;
  if not found or not is_member(v.bulletin_id) then
    raise exception 'Pitch missing';
  end if;
  -- Earlier conferences are the record: read-only.
  if not exists (select 1 from bulletins b where b.id = v.bulletin_id and b.conference_id = v.conference_id) then
    raise exception 'That pitch is from an earlier conference, so it can''t be changed.';
  end if;
  return v;
end;
$$;

-- Claim the producer role. Fails if someone else holds it.
create or replace function claim_producer(p_bulletin_id text, p_name text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v bulletins;
begin
  if not is_member(p_bulletin_id) then
    raise exception 'Bulletin missing';
  end if;
  select * into v from bulletins where id = p_bulletin_id for update;
  -- A producer who is no longer a member (removed, or the code changed) doesn't
  -- hold the role any more, so it can be claimed.
  if v.producer_user is not null and v.producer_user <> auth.uid()
     and exists (select 1 from newsroom_members m where m.bulletin_id = p_bulletin_id and m.user_id = v.producer_user) then
    raise exception '% is already the producer.', coalesce(v.producer_name, 'Someone');
  end if;
  update bulletins set producer_user = auth.uid(), producer_name = left(coalesce(nullif(trim(p_name), ''), 'Producer'), 60),
                       producer_since = coalesce(case when v.producer_user = auth.uid() then v.producer_since end, now())
  where id = p_bulletin_id;
end;
$$;

-- Whenever a membership goes (a code change that removes members, "Remove
-- members", or by hand), a producer who was that member loses the role, so the
-- newsroom isn't left with a producer nobody can reach.
create or replace function release_removed_producer()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update bulletins set producer_user = null, producer_name = null, producer_since = null
  where id = old.bulletin_id and producer_user = old.user_id;
  return null;
end;
$$;
drop trigger if exists newsroom_members_release_producer on newsroom_members;
create trigger newsroom_members_release_producer after delete on newsroom_members
  for each row execute function release_removed_producer();

-- Step down, so someone else can claim it.
create or replace function release_producer(p_bulletin_id text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_producer(p_bulletin_id);
  update bulletins set producer_user = null, producer_name = null, producer_since = null where id = p_bulletin_id;
end;
$$;

-- Helpers (internal: only called by the functions and trigger below).
create or replace function is_follow_source(p_source text)
returns boolean language sql immutable as $$
  select coalesce(p_source in ('bbc', 'men'), false)
$$;

create or replace function follow_answered(p text)
returns boolean language sql immutable as $$
  select length(regexp_replace(coalesce(p, ''), '\s', '', 'g')) >= 3
$$;

-- What's still unanswered, as a readable list, or null when all three are done.
create or replace function follow_missing(p_when text, p_origin text, p_angle text)
returns text language sql immutable as $$
  select nullif(array_to_string(array_remove(array[
    case when not follow_answered(p_when)   then 'when it actually happened' end,
    case when not follow_answered(p_origin) then 'who the original source is' end,
    case when not follow_answered(p_angle)  then 'what''s new, or our angle' end
  ], null), ', '), '')
$$;

-- One line of text: whitespace collapsed, capped.
create or replace function one_line(p text, p_max int)
returns text language sql immutable as $$
  select nullif(left(trim(regexp_replace(coalesce(p, ''), '\s+', ' ', 'g')), p_max), '')
$$;

-- A page's claimed date, or null if it isn't one.
create or replace function safe_timestamptz(p text)
returns timestamptz language plpgsql stable as $$
declare
  v timestamptz;
begin
  if p is null or trim(p) = '' or length(p) > 40 then
    return null;
  end if;
  v := trim(p)::timestamptz;
  return case when v between '1990-01-01'::timestamptz and '2100-01-01'::timestamptz then v end;
exception when others then
  return null;
end;
$$;

-- The note that opens a picked follow-up story's script. Every line is a
-- [direction], so if it's left in it goes to Cuez as instructions, not as
-- words to read. Square brackets in the answers become round ones.
create or replace function follow_note(v pitches)
returns text language sql immutable as $$
  select concat_ws(E'\n',
    '[FOLLOW-UP NOTE: delete these lines once the story is written]',
    '[Follow-up to ' || case v.source when 'bbc' then 'BBC News' else 'Manchester Evening News' end
      || coalesce(': "' || translate(one_line(v.source_title, 300), '[]', '()') || '"', '') || ']',
    '[When it happened: ' || translate(one_line(v.follow_when, 300), '[]', '()') || ']',
    '[Original source: ' || translate(one_line(v.follow_origin, 300), '[]', '()') || ']',
    '[What''s new / our angle: ' || translate(one_line(v.follow_angle, 500), '[]', '()') || ']')
$$;

-- Belt and braces: whatever the route, a follow-up pitch can't become 'picked'
-- with its questions unanswered.
create or replace function pitches_follow_gate()
returns trigger language plpgsql as $$
declare
  v_missing text;
begin
  if new.status = 'picked' and is_follow_source(new.source)
     and (tg_op = 'INSERT' or old.status is distinct from 'picked') then
    v_missing := follow_missing(new.follow_when, new.follow_origin, new.follow_angle);
    if v_missing is not null then
      raise exception 'Follow-up pitch needs: %.', v_missing;
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists pitches_follow_gate on pitches;
create trigger pitches_follow_gate before insert or update on pitches
  for each row execute function pitches_follow_gate();

-- Anyone in the newsroom can pitch (usually the producer types them in).
-- A pitch dropped in from the PA wire also passes p_source 'pa' and its link.
-- A BBC/MEN link also passes what the link lookup found on the page. Drop the
-- older versions so calls without the new arguments aren't ambiguous.
drop function if exists add_pitch(text, text, text, text, text);
drop function if exists add_pitch(text, text, text, text, text, text, text);
create or replace function add_pitch(p_bulletin_id text, p_slug text, p_angle text, p_format text, p_pitched_by text,
                                     p_source text default null, p_source_url text default null,
                                     p_source_title text default null, p_source_description text default null,
                                     p_source_published_at text default null, p_source_modified_at text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_conf uuid;
  v_id uuid := gen_random_uuid();
  v_source text := nullif(lower(trim(coalesce(p_source, ''))), '');
  v_url text := nullif(trim(coalesce(p_source_url, '')), '');
  v_follow boolean;
begin
  if not is_member(p_bulletin_id) then
    raise exception 'Bulletin missing';
  end if;
  if coalesce(trim(p_slug), '') = '' then
    raise exception 'Give the pitch a slug.';
  end if;
  if v_source is not null and v_source not in ('pa', 'bbc', 'men') then
    raise exception 'Unknown pitch source.';
  end if;
  if v_url is not null and (v_url !~* '^https?://[^[:space:]]+$' or length(v_url) > 2000) then
    raise exception 'The source link must be a web address starting http:// or https://.';
  end if;
  v_follow := is_follow_source(v_source);
  v_conf := current_conference(p_bulletin_id);
  insert into pitches (id, bulletin_id, conference_id, slug, angle, format, pitched_by, created_by, position, source, source_url,
                       source_title, source_description, source_published_at, source_modified_at)
  values (v_id, p_bulletin_id, v_conf, left(trim(p_slug), 80), left(coalesce(trim(p_angle), ''), 500),
          left(coalesce(trim(p_format), ''), 20), left(coalesce(trim(p_pitched_by), ''), 60), auth.uid(),
          coalesce((select max(position) + 1 from pitches where bulletin_id = p_bulletin_id and conference_id = v_conf), 0),
          v_source, v_url,
          case when v_follow or v_source = 'pa' then one_line(p_source_title, 300) end,
          case when v_follow then one_line(p_source_description, 500) end,
          case when v_follow then safe_timestamptz(p_source_published_at) end,
          case when v_follow then safe_timestamptz(p_source_modified_at) end);
  return v_id;
end;
$$;

-- Whoever added a follow-up pitch, or the producer, answers its three questions
-- (from the pencil on its card), and can fix its slug at the same time.
-- Blanks are fine until it's picked; a picked one must stay fully answered.
drop function if exists set_follow_answers(uuid, text, text, text);
create or replace function set_follow_answers(p_pitch_id uuid, p_when text, p_origin text, p_angle text, p_slug text default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  v pitches;
  v_producer uuid;
  v_when text := one_line(p_when, 300);
  v_origin text := one_line(p_origin, 300);
  v_angle text := one_line(p_angle, 500);
  v_missing text;
begin
  v := member_pitch(p_pitch_id);
  if not is_follow_source(v.source) then
    raise exception 'Only BBC News and MEN pitches have follow-up questions.';
  end if;
  select producer_user into v_producer from bulletins where id = v.bulletin_id;
  if v.created_by is distinct from auth.uid() and v_producer is distinct from auth.uid() then
    raise exception 'Only whoever added this pitch, or the producer, can answer its follow-up questions.';
  end if;
  if v.status = 'picked' then
    v_missing := follow_missing(v_when, v_origin, v_angle);
    if v_missing is not null then
      raise exception 'Follow-up pitch needs: %.', v_missing;
    end if;
  end if;
  if p_slug is not null and trim(p_slug) = '' then
    raise exception 'Give the pitch a slug.';
  end if;
  update pitches set follow_when = v_when, follow_origin = v_origin, follow_angle = v_angle,
                     slug = coalesce(left(nullif(trim(p_slug), ''), 80), slug)
  where id = p_pitch_id;
end;
$$;

-- Edit or withdraw a pitch that hasn't been decided: its author or the producer.
create or replace function update_pitch(p_pitch_id uuid, p_slug text, p_angle text, p_format text, p_pitched_by text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v pitches;
  v_producer uuid;
begin
  v := member_pitch(p_pitch_id);
  select producer_user into v_producer from bulletins where id = v.bulletin_id;
  if v.created_by is distinct from auth.uid() and v_producer is distinct from auth.uid() then
    raise exception 'Only whoever added this pitch, or the producer, can change it.';
  end if;
  if v.status <> 'pitched' then
    raise exception 'This pitch has already been decided.';
  end if;
  if coalesce(trim(p_slug), '') = '' then
    raise exception 'Give the pitch a slug.';
  end if;
  update pitches set slug = left(trim(p_slug), 80), angle = left(coalesce(trim(p_angle), ''), 500),
                     format = left(coalesce(trim(p_format), ''), 20), pitched_by = left(coalesce(trim(p_pitched_by), ''), 60)
  where id = p_pitch_id;
end;
$$;

create or replace function delete_pitch(p_pitch_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v pitches;
  v_producer uuid;
begin
  v := member_pitch(p_pitch_id);
  select producer_user into v_producer from bulletins where id = v.bulletin_id;
  if v.created_by is distinct from auth.uid() and v_producer is distinct from auth.uid() then
    raise exception 'Only whoever added this pitch, or the producer, can remove it.';
  end if;
  if v.status <> 'pitched' then
    raise exception 'This pitch has already been decided.';
  end if;
  delete from pitches where id = p_pitch_id;
end;
$$;

-- Producer picks a pitch: it becomes a story at the end of the running order
-- (above END OF PROGRAMME), carrying the pitch as its brief and its source link.
drop function if exists pick_pitch(uuid);
create or replace function pick_pitch(p_pitch_id uuid, p_follow_when text default null,
                                      p_follow_origin text default null, p_follow_angle text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v pitches;
  v_story uuid := gen_random_uuid();
  v_order text[];
  v_idx int;
  v_format text;
  v_missing text;
  v_note text;
begin
  v := member_pitch(p_pitch_id);
  perform require_producer(v.bulletin_id);
  if v.status = 'picked' then
    raise exception 'Already picked.';
  end if;
  if is_follow_source(v.source) then
    if p_follow_when   is not null then v.follow_when   := one_line(p_follow_when, 300); end if;
    if p_follow_origin is not null then v.follow_origin := one_line(p_follow_origin, 300); end if;
    if p_follow_angle  is not null then v.follow_angle  := one_line(p_follow_angle, 500); end if;
    v_missing := follow_missing(v.follow_when, v.follow_origin, v.follow_angle);
    if v_missing is not null then
      raise exception 'Follow-up pitch needs: %.', v_missing;
    end if;
    v_note := follow_note(v);
  end if;
  select array(select jsonb_array_elements_text(order_ids)), coalesce(nullif(v.format, ''), formats->>0, 'READ')
    into v_order, v_format
  from bulletins where id = v.bulletin_id for update;

  insert into stories (id, bulletin_id, slug, format, reporter, duration, rev, brief, pitched_by, pitch_id, source_url, script, script_seed)
  values (v_story, v.bulletin_id, upper(v.slug), v_format, left(coalesce(trim(v.pitched_by), ''), 60), 10, 1, nullif(v.angle, ''),
          nullif(v.pitched_by, ''), v.id, v.source_url, coalesce(v_note, ''), v_note);

  v_idx := array_position(v_order, 'marker-line');
  if v_idx is not null then
    v_order := v_order[1:v_idx-1] || v_story::text || v_order[v_idx:];
  else
    v_order := v_order || v_story::text || 'marker-line';
  end if;
  update bulletins set order_ids = to_jsonb(v_order), updated_at = now() where id = v.bulletin_id;
  update pitches set status = 'picked', story_id = v_story, spike_reason = null, decided_at = now(),
                     follow_when = v.follow_when, follow_origin = v.follow_origin, follow_angle = v.follow_angle
  where id = p_pitch_id;
  return v_story;
end;
$$;

-- Undo a pick, removing its story, but only while nobody has written it yet
-- (and it hasn't gone to Cuez). A story deleted from the running order
-- already can always be un-picked.
create or replace function unpick_pitch(p_pitch_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v pitches;
  s stories;
begin
  v := member_pitch(p_pitch_id);
  perform require_producer(v.bulletin_id);
  if v.status <> 'picked' then
    raise exception 'This pitch isn''t picked.';
  end if;
  perform 1 from bulletins where id = v.bulletin_id for update;
  select * into s from stories where id = v.story_id for update;
  if found then
    if coalesce(s.script, '') not in ('', coalesce(s.script_seed, '')) or s.cuez_item_uid is not null or s.cuez_pending_uid is not null then
      raise exception '"%" has been worked on. Delete it from the running order first if you want to drop it.', s.slug;
    end if;
    -- Someone may be writing it right now with nothing saved yet: their text
    -- would be lost and their save would fail. Any live lock counts, even the
    -- producer's own in another tab.
    if s.locked_by_session is not null and s.locked_at is not null and now_ms() - s.locked_at <= lock_stale_ms() then
      raise exception '% is editing "%" right now, so it can''t be dropped. Try again when they''ve closed it.', coalesce(s.locked_by_name, 'Someone'), s.slug;
    end if;
    delete from stories where id = s.id;
    update bulletins set order_ids = to_jsonb(array_remove(array(select jsonb_array_elements_text(order_ids)), s.id::text)),
                         updated_at = now()
    where id = v.bulletin_id;
  end if;
  -- Drop also invalidates Undo for a story already deleted from the rundown.
  -- The bulletin lock serialises this with delete_story and restore_story.
  delete from deleted_stories where id = v.story_id and bulletin_id = v.bulletin_id;
  update pitches set status = 'pitched', story_id = null, decided_at = null where id = p_pitch_id;
end;
$$;

-- Producer decides how a picked story is covered: sets its format in the
-- running order. Refused while someone is editing it (they'd overwrite it on
-- save); the revision moves on, so a story already sent shows as changed.
create or replace function set_story_format(p_story_id uuid, p_format text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v stories;
begin
  v := member_story(p_story_id);
  perform require_producer(v.bulletin_id);
  if v.type = 'segment' then
    raise exception 'Segments don''t have a format.';
  end if;
  if locked_by_other(v) then
    raise exception '% is editing "%". Change the format in the editor instead.', coalesce(v.locked_by_name, 'Someone'), v.slug;
  end if;
  update stories set format = left(coalesce(trim(p_format), ''), 20), rev = v.rev + 1 where id = p_story_id;
end;
$$;

-- Assign directly from a picked pitch without opening the script editor.
create or replace function set_story_reporter(p_story_id uuid, p_reporter text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v stories;
  v_reporter text := coalesce(trim(p_reporter), '');
begin
  v := member_story(p_story_id);
  perform require_producer(v.bulletin_id);
  if not exists (
    select 1 from pitches p join bulletins b on b.id = p.bulletin_id
    where p.id = v.pitch_id and p.story_id = v.id and p.status = 'picked'
      and p.bulletin_id = v.bulletin_id and p.conference_id = b.conference_id
  ) then
    raise exception 'This story is not a picked pitch in the current conference.';
  end if;
  if length(v_reporter) > 60 then raise exception 'Reporter names must be 60 characters or fewer.'; end if;
  if v.reporter = v_reporter then return; end if;
  -- Even this producer may have an unsaved editor open in another tab.
  if v.locked_by_session is not null and v.locked_at is not null and now_ms() - v.locked_at <= lock_stale_ms() then
    raise exception '% is editing "%". Change the reporter in the editor instead.', coalesce(v.locked_by_name, 'Someone'), v.slug;
  end if;
  update stories set reporter = v_reporter, rev = v.rev + 1 where id = p_story_id;
end;
$$;

-- Producer spikes a pitch, optionally saying why (kept for the record).
-- Spiking an already spiked pitch just updates the reason.
create or replace function spike_pitch(p_pitch_id uuid, p_reason text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v pitches;
begin
  v := member_pitch(p_pitch_id);
  perform require_producer(v.bulletin_id);
  if v.status = 'picked' then
    raise exception 'Un-pick it first.';
  end if;
  update pitches set status = 'spiked', spike_reason = nullif(left(trim(coalesce(p_reason, '')), 300), ''),
                     decided_at = coalesce(v.decided_at, now())
  where id = p_pitch_id;
end;
$$;

create or replace function unspike_pitch(p_pitch_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare
  v pitches;
begin
  v := member_pitch(p_pitch_id);
  perform require_producer(v.bulletin_id);
  if v.status = 'spiked' then
    update pitches set status = 'pitched', decided_at = null where id = p_pitch_id;
  end if;
end;
$$;

-- Claim the newsroom for a Cuez send (used by the send-to-cuez function only).
-- Returns false if another send started within p_stale_seconds.
create or replace function claim_cuez_send(p_bulletin_id text, p_stale_seconds int)
returns boolean language plpgsql as $$
declare
  v_count int;
begin
  update bulletins set cuez_sending_at = now()
  where id = p_bulletin_id
    and (cuez_sending_at is null or cuez_sending_at < now() - make_interval(secs => p_stale_seconds));
  get diagnostics v_count = row_count;
  return v_count > 0;
end;
$$;

-- ==========================================================================
-- ADMIN
-- ==========================================================================
-- Admin actions are available two ways:
--   * admin.html, signed in with an email/password account listed in `admins`
--   * the SQL Editor (which runs as the database owner)
-- Nothing here is callable by students' anonymous sessions.
--
-- Make yourself an admin (once): create a user under Authentication → Users →
-- Add user (tick "Auto Confirm User"), then run:
--   insert into admins (user_id, email)
--   select id, email from auth.users where email = 'you@mmu.ac.uk';
--
-- SQL Editor equivalents of the admin page:
--   select * from create_newsroom('Newsday Blue');
--   select set_newsroom_code('bulletin-newsday-blue');            -- new code, removes members
--   select set_newsroom_code('bulletin-newsday-blue', null, false); -- new code, keeps members
--   select * from admin_newsrooms();

create table if not exists admins (
  user_id   uuid primary key,
  email     text,
  added_at  timestamptz not null default now()
);
alter table admins enable row level security;  -- no policies: unreadable from the browser
revoke all on admins from anon, authenticated;

create or replace function is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from admins a where a.user_id = auth.uid());
$$;

-- Raises unless the caller is a listed admin, or is the SQL Editor (no user,
-- connected directly as the database owner rather than through the API).
create or replace function require_admin()
returns void language plpgsql stable security definer set search_path = public as $$
begin
  if is_admin() then return; end if;
  if auth.uid() is null and session_user in ('postgres', 'supabase_admin') then return; end if;
  raise exception 'Admins only.';
end;
$$;

-- Readable 8-character code from an alphabet without 0/O or 1/I/L.
create or replace function random_code()
returns text language plpgsql volatile as $$
declare
  v_alphabet text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  v_hex text := replace(gen_random_uuid()::text, '-', '');
  v_out text := '';
begin
  for i in 0..7 loop
    v_out := v_out || substr(v_alphabet, 1 + (('x' || substr(v_hex, i * 2 + 1, 2))::bit(8)::int % length(v_alphabet)), 1);
  end loop;
  return substr(v_out, 1, 4) || '-' || substr(v_out, 5, 4);
end;
$$;

create or replace function create_newsroom(p_name text, p_code text default null)
returns table (newsroom_id text, join_code text)
language plpgsql security definer set search_path = public as $$
declare
  v_id text := 'bulletin-' || trim(both '-' from regexp_replace(lower(coalesce(p_name, '')), '[^a-z0-9]+', '-', 'g'));
  v_code text := coalesce(nullif(trim(p_code), ''), random_code());
  v_story uuid := gen_random_uuid();
begin
  perform require_admin();
  perform pg_advisory_xact_lock(hashtext('moira-desk:codes'));
  if v_id = 'bulletin-' then
    raise exception 'Give the newsroom a name.';
  end if;
  if exists (select 1 from bulletins b where b.id = v_id) then
    raise exception 'A newsroom with the id % already exists.', v_id;
  end if;
  if length(regexp_replace(upper(v_code), '[^A-Z0-9]', '', 'g')) < 6 then
    raise exception 'Codes need at least 6 letters or numbers.';
  end if;
  if exists (select 1 from newsroom_codes c where c.code_hash = code_hash(v_code)) or exists (select 1 from tutor_join_codes c where c.code_hash = code_hash(v_code)) then
    raise exception 'That code is already used by another newsroom.';
  end if;

  insert into bulletins (id, name, order_ids) values (v_id, trim(p_name), jsonb_build_array(v_story::text, 'marker-line'));
  insert into stories (id, bulletin_id, slug, script, format, duration)
  values (v_story, v_id, 'TOP STORY', 'Good evening. Welcome to the news from ' || trim(p_name) || '...', 'OVO', 30);
  insert into newsroom_codes (bulletin_id, code_hash) values (v_id, code_hash(v_code));
  return query select v_id, v_code;
end;
$$;

-- New code for a newsroom (also gives one to a newsroom created before codes existed).
create or replace function set_newsroom_code(p_newsroom_id text, p_code text default null, p_remove_members boolean default true)
returns text language plpgsql security definer set search_path = public as $$
declare
  v_code text := coalesce(nullif(trim(p_code), ''), random_code());
begin
  perform require_admin();
  perform pg_advisory_xact_lock(hashtext('moira-desk:codes'));
  if not exists (select 1 from bulletins b where b.id = p_newsroom_id) then
    raise exception 'No newsroom with the id %.', p_newsroom_id;
  end if;
  if length(regexp_replace(upper(v_code), '[^A-Z0-9]', '', 'g')) < 6 then
    raise exception 'Codes need at least 6 letters or numbers.';
  end if;
  if exists (select 1 from newsroom_codes c where c.code_hash = code_hash(v_code) and c.bulletin_id <> p_newsroom_id) or exists (select 1 from tutor_join_codes c where c.code_hash = code_hash(v_code)) then
    raise exception 'That code is already used by another newsroom.';
  end if;
  insert into newsroom_codes (bulletin_id, code_hash, updated_at) values (p_newsroom_id, code_hash(v_code), now())
  on conflict (bulletin_id) do update set code_hash = excluded.code_hash, updated_at = now();
  -- Rotating the main code closes the tutor-code route too.
  delete from tutor_join_codes where bulletin_id = p_newsroom_id;
  if p_remove_members then
    delete from newsroom_members m where m.bulletin_id = p_newsroom_id;
  end if;
  return v_code;
end;
$$;

create or replace function rename_newsroom(p_newsroom_id text, p_name text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_admin();
  if coalesce(trim(p_name), '') = '' then raise exception 'Give the newsroom a name.'; end if;
  update bulletins set name = trim(p_name), updated_at = now() where id = p_newsroom_id;
  if not found then raise exception 'No newsroom with the id %.', p_newsroom_id; end if;
end;
$$;

-- Deletes the newsroom, its stories, code and memberships. Cuez is untouched.
create or replace function delete_newsroom(p_newsroom_id text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_admin();
  delete from bulletins where id = p_newsroom_id;
  if not found then raise exception 'No newsroom with the id %.', p_newsroom_id; end if;
end;
$$;

create or replace function remove_newsroom_members(p_newsroom_id text)
returns integer language plpgsql security definer set search_path = public as $$
declare v_count int;
begin
  perform require_admin();
  delete from newsroom_members where bulletin_id = p_newsroom_id;
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

-- Point a newsroom at a Cuez episode and part (nulls clear it), recording the
-- template's prompter read speed. Optionally mark every story as not sent,
-- e.g. when moving to a new day's episode.
drop function if exists set_cuez_target(text, text, text, text, text, boolean);
create or replace function set_cuez_target(
  p_newsroom_id text, p_episode_id text, p_episode_title text,
  p_part_uid text, p_part_title text, p_clear_sent boolean default false,
  p_read_speed integer default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_uuid text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
begin
  perform require_admin();
  if (p_episode_id is null) <> (p_part_uid is null) then
    raise exception 'Set both the episode and the part, or neither.';
  end if;
  if p_episode_id is not null and (p_episode_id !~* v_uuid or p_part_uid !~* v_uuid) then
    raise exception 'Episode and part must be Cuez IDs.';
  end if;
  update bulletins set
    cuez_episode_id = lower(p_episode_id), cuez_episode_title = p_episode_title,
    cuez_part_uid = lower(p_part_uid), cuez_part_title = p_part_title,
    cuez_read_speed = case when p_read_speed between 60 and 400 then p_read_speed else cuez_read_speed end,
    updated_at = now()
  where id = p_newsroom_id;
  if not found then raise exception 'No newsroom with the id %.', p_newsroom_id; end if;
  if p_clear_sent then
    update stories set cuez_item_uid = null, cuez_sent_at = null, cuez_sent_rev = null, cuez_item_number = null,
                       cuez_pending_uid = null, cuez_pending_at = null, cuez_pending_rev = null, cuez_pending_plan = null
    where bulletin_id = p_newsroom_id and (cuez_item_uid is not null or cuez_pending_uid is not null);
  end if;
end;
$$;

-- The return columns grew (producer and conference), so drop the old shape first.
drop function if exists admin_newsrooms();
create or replace function admin_newsrooms()
returns table (
  newsroom_id text, name text, members bigint, stories bigint, sent_stories bigint,
  has_code boolean, code_updated_at timestamptz,
  cuez_episode_id text, cuez_episode_title text, cuez_part_uid text, cuez_part_title text,
  created_at timestamptz,
  producer_name text, conference_started_at timestamptz, pitches bigint, picked bigint)
language plpgsql stable security definer set search_path = public as $$
begin
  perform require_admin();
  return query
    select b.id, coalesce(b.name, b.id),
           (select count(*) from newsroom_members m where m.bulletin_id = b.id),
           (select count(*) from stories s where s.bulletin_id = b.id and s.type is distinct from 'segment'),
           (select count(*) from stories s where s.bulletin_id = b.id and s.cuez_item_uid is not null),
           c.bulletin_id is not null, c.updated_at,
           b.cuez_episode_id, b.cuez_episode_title, b.cuez_part_uid, b.cuez_part_title, b.created_at,
           b.producer_name, b.conference_started_at,
           (select count(*) from pitches p where p.bulletin_id = b.id and p.conference_id = b.conference_id),
           (select count(*) from pitches p where p.bulletin_id = b.id and p.conference_id = b.conference_id and p.status = 'picked')
    from bulletins b left join newsroom_codes c on c.bulletin_id = b.id
    order by b.created_at desc;
end;
$$;

-- ── News conference, from the EP's side ─────────────────────────────────

-- A fresh conference for a newsroom: a clean board, and the producer role is
-- free for anyone to claim. Earlier pitches are kept for the record.
create or replace function start_conference(p_newsroom_id text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_admin();
  update bulletins set conference_id = gen_random_uuid(), conference_started_at = now(),
                       producer_user = null, producer_name = null, producer_since = null
  where id = p_newsroom_id;
  if not found then raise exception 'No newsroom with the id %.', p_newsroom_id; end if;
end;
$$;

-- Free the producer role (a laptop died, or the wrong person claimed it).
create or replace function clear_producer(p_newsroom_id text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_admin();
  update bulletins set producer_user = null, producer_name = null, producer_since = null where id = p_newsroom_id;
  if not found then raise exception 'No newsroom with the id %.', p_newsroom_id; end if;
end;
$$;

-- The EP's note on a pitch: advice for the group, not a decision.
create or replace function set_pitch_note(p_pitch_id uuid, p_note text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_admin();
  update pitches set ep_note = nullif(left(trim(coalesce(p_note, '')), 500), '') where id = p_pitch_id;
  if not found then raise exception 'Pitch missing'; end if;
end;
$$;

-- Everything the EP wall and the report need for the chosen newsrooms: the
-- current conference's pitches, the running order (scripts optional) and EP feedback.
create or replace function conference_snapshot(p_newsroom_ids text[], p_scripts boolean default false)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', b.id, 'name', coalesce(b.name, b.id),
      'producer_name', b.producer_name, 'producer_since', b.producer_since,
      'conference_started_at', b.conference_started_at,
      'target_duration', b.target_duration,
      'cuez_episode_title', b.cuez_episode_title, 'cuez_part_title', b.cuez_part_title,
      'order', b.order_ids,
      'pitches', coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', p.id, 'slug', p.slug, 'angle', p.angle, 'format', p.format, 'pitched_by', p.pitched_by,
          'status', p.status, 'spike_reason', p.spike_reason, 'ep_note', p.ep_note,
          'story_id', p.story_id, 'created_at', p.created_at, 'decided_at', p.decided_at,
          'source', p.source, 'source_type', p.source_type, 'source_url', p.source_url,
          'source_title', p.source_title, 'source_published_at', p.source_published_at,
          'source_modified_at', p.source_modified_at,
          'follow_when', p.follow_when, 'follow_origin', p.follow_origin, 'follow_angle', p.follow_angle
        ) order by p.position)
        from pitches p where p.bulletin_id = b.id and p.conference_id = b.conference_id), '[]'::jsonb),
      'stories', coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', s.id, 'slug', s.slug, 'format', s.format, 'presenter', s.presenter, 'reporter', s.reporter,
          'duration', s.duration, 'completed', s.completed, 'is_floated', s.is_floated, 'type', s.type,
          'brief', s.brief, 'pitched_by', s.pitched_by, 'rev', s.rev, 'source_url', s.source_url,
          'cuez_item_uid', s.cuez_item_uid, 'cuez_item_number', s.cuez_item_number,
          'cuez_sent_rev', s.cuez_sent_rev, 'cuez_pending_uid', s.cuez_pending_uid,
          'script', case when p_scripts then s.script end
        ))
        from stories s where s.bulletin_id = b.id), '[]'::jsonb),
      'feedback', coalesce((
        select jsonb_agg(jsonb_build_object(
          'id', f.id, 'story_id', f.story_id, 'story_slug', f.story_slug, 'quote', f.quote, 'body', f.body,
          'created_at', f.created_at, 'updated_at', f.updated_at
        ) order by f.created_at, f.id)
        from ep_feedback f where f.bulletin_id = b.id and f.conference_id = b.conference_id), '[]'::jsonb)
    ) order by coalesce(b.name, b.id))
    from bulletins b where b.id = any(p_newsroom_ids)), '[]'::jsonb);
end;
$$;

create or replace function admin_conference(p_newsroom_ids text[], p_scripts boolean default false)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform require_admin();
  return conference_snapshot(p_newsroom_ids, p_scripts);
end;
$$;

-- Staff accounts and explicit newsroom assignments. No direct browser access.
create table if not exists tutors (
  user_id uuid primary key references auth.users(id) on delete cascade,
  added_at timestamptz not null default now()
);
create table if not exists tutor_newsroom_access (
  user_id uuid not null references tutors(user_id) on delete cascade,
  bulletin_id text not null references bulletins(id) on delete cascade,
  primary key (user_id, bulletin_id)
);
alter table tutors enable row level security;
alter table tutor_newsroom_access enable row level security;
revoke all on tutors, tutor_newsroom_access from public, anon, authenticated;

create or replace function is_tutor()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from tutors t where t.user_id = auth.uid());
$$;

create or replace function can_tutor_newsroom(p_newsroom_id text)
returns boolean language sql stable security definer set search_path = public as $$
  select is_admin() or exists (
    select 1 from tutor_newsroom_access t
    where t.user_id = auth.uid() and t.bulletin_id = p_newsroom_id
  );
$$;

-- Account creation remains in Supabase Auth. This only assigns confirmed staff.
create or replace function set_tutor_access(p_email text, p_newsroom_ids text[])
returns void language plpgsql security definer set search_path = public as $$
declare v_user uuid;
begin
  perform require_admin();
  select u.id into v_user from auth.users u
  where lower(u.email) = lower(trim(p_email))
    and u.email_confirmed_at is not null and not coalesce(u.is_anonymous, false);
  if v_user is null then
    raise exception 'Create and confirm this staff email account in Supabase Authentication first.';
  end if;
  if exists (select 1 from unnest(p_newsroom_ids) as requested(newsroom_id)
             where requested.newsroom_id is null or not exists
               (select 1 from bulletins b where b.id = requested.newsroom_id)) then
    raise exception 'One of the selected newsrooms no longer exists.';
  end if;
  insert into tutors (user_id) values (v_user) on conflict do nothing;
  perform 1 from tutors where user_id = v_user for update;
  delete from tutor_newsroom_access where user_id = v_user;
  insert into tutor_newsroom_access (user_id, bulletin_id)
    select v_user, id from (select distinct unnest(p_newsroom_ids) id) selected;
end;
$$;

create or replace function remove_tutor(p_user_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_admin();
  delete from tutors where user_id = p_user_id;
end;
$$;

create or replace function admin_tutors()
returns table (user_id uuid, email text, newsroom_ids text[])
language plpgsql stable security definer set search_path = public as $$
begin
  perform require_admin();
  return query select t.user_id, u.email::text,
    array(select a.bulletin_id from tutor_newsroom_access a where a.user_id = t.user_id order by a.bulletin_id)
  from tutors t join auth.users u on u.id = t.user_id order by u.email;
end;
$$;

create or replace function tutor_newsrooms()
returns table (newsroom_id text, name text, producer_name text, pitches bigint, picked bigint,
               members bigint, stories bigint, tutor_code_available boolean)
language plpgsql stable security definer set search_path = public as $$
begin
  if not (is_admin() or is_tutor()) then raise exception 'Staff access required.'; end if;
  return query select b.id, coalesce(b.name, b.id), b.producer_name,
    (select count(*) from pitches p where p.bulletin_id = b.id and p.conference_id = b.conference_id),
    (select count(*) from pitches p where p.bulletin_id = b.id and p.conference_id = b.conference_id and p.status = 'picked'),
    (select count(*) from newsroom_members m where m.bulletin_id = b.id),
    (select count(*) from stories s where s.bulletin_id = b.id and s.type is distinct from 'segment'),
    exists (select 1 from tutor_join_codes c where c.bulletin_id = b.id)
  from bulletins b where can_tutor_newsroom(b.id) order by coalesce(b.name, b.id);
end;
$$;

create or replace function get_tutor_join_code(p_newsroom_id text)
returns text language plpgsql stable security definer set search_path = public as $$
declare v_code text;
begin
  if not can_tutor_newsroom(p_newsroom_id) then raise exception 'Newsroom unavailable.'; end if;
  select join_code into v_code from tutor_join_codes where bulletin_id = p_newsroom_id;
  return v_code;
end;
$$;

-- Only an admin can create, rotate or disable the second code. Replacing it
-- stops future joins with the previous code; existing memberships remain.
create or replace function set_tutor_join_code(p_newsroom_id text, p_enabled boolean default true)
returns text language plpgsql security definer set search_path = public as $$
declare v_code text;
begin
  perform require_admin();
  perform pg_advisory_xact_lock(hashtext('moira-desk:codes'));
  if not exists (select 1 from bulletins where id = p_newsroom_id) then raise exception 'Newsroom unavailable.'; end if;
  if not coalesce(p_enabled, false) then
    delete from tutor_join_codes where bulletin_id = p_newsroom_id;
    return null;
  end if;
  loop
    v_code := random_code();
    exit when not exists (select 1 from newsroom_codes where code_hash = public.code_hash(v_code))
      and not exists (select 1 from tutor_join_codes where code_hash = public.code_hash(v_code));
  end loop;
  insert into tutor_join_codes (bulletin_id, join_code, code_hash) values (p_newsroom_id, v_code, public.code_hash(v_code))
  on conflict (bulletin_id) do update set join_code = excluded.join_code, code_hash = excluded.code_hash, updated_at = now();
  return v_code;
end;
$$;

create or replace function tutor_conference(p_newsroom_ids text[], p_scripts boolean default false)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not (is_admin() or is_tutor()) then raise exception 'Staff access required.'; end if;
  if exists (select 1 from unnest(p_newsroom_ids) id where id is null or not can_tutor_newsroom(id)) then
    raise exception 'One or more newsrooms are unavailable. Refresh your newsroom list.';
  end if;
  return conference_snapshot(p_newsroom_ids, p_scripts);
end;
$$;

create or replace function tutor_set_pitch_note(p_pitch_id uuid, p_note text)
returns void language plpgsql security definer set search_path = public as $$
declare v_room text; v_conf uuid;
begin
  select bulletin_id, conference_id into v_room, v_conf from pitches where id = p_pitch_id;
  if not found or not can_tutor_newsroom(v_room) then raise exception 'Pitch unavailable.'; end if;
  if not exists (select 1 from bulletins where id = v_room and conference_id = v_conf) then
    raise exception 'This conference has ended. Refresh the wall.';
  end if;
  update pitches set ep_note = nullif(left(trim(coalesce(p_note, '')), 500), '') where id = p_pitch_id;
end;
$$;

revoke execute on function is_tutor(), can_tutor_newsroom(text), set_tutor_access(text, text[]),
  remove_tutor(uuid), admin_tutors(), tutor_newsrooms(), get_tutor_join_code(text),
  set_tutor_join_code(text, boolean), conference_snapshot(text[], boolean),
  tutor_conference(text[], boolean), tutor_set_pitch_note(uuid, text)
from public, anon, authenticated;
grant execute on function is_tutor(), set_tutor_access(text, text[]), remove_tutor(uuid), admin_tutors(),
  tutor_newsrooms(), get_tutor_join_code(text), set_tutor_join_code(text, boolean),
  tutor_conference(text[], boolean), tutor_set_pitch_note(uuid, text)
to authenticated;


drop view if exists newsroom_overview;

-- ==========================================================================
-- Function permissions. Postgres lets PUBLIC execute new functions by
-- default, so revoke everything, then grant only what's needed.
-- ==========================================================================

revoke execute on function
  is_member(text), code_hash(text), my_newsrooms(), join_newsroom(text),
  now_ms(), lock_stale_ms(), member_story(uuid), locked_by_other(stories), check_story_values(text, text),
  create_story(text, uuid, jsonb), delete_story(text, uuid), move_story(text, text, text),
  restore_story(text, uuid, int), save_story(uuid, jsonb, int),
  lock_story(uuid, text, text), take_lock(uuid, text, text), renew_lock(uuid, text), unlock_story(uuid, text),
  save_slug(uuid, text, text), set_story_status(uuid, text), set_story_floated(uuid, boolean),
  mark_story_not_sent(uuid), claim_cuez_send(text, int),
  current_conference(text), require_producer(text), member_pitch(uuid), release_removed_producer(),
  is_follow_source(text), follow_answered(text), follow_missing(text, text, text), one_line(text, int),
  safe_timestamptz(text), follow_note(pitches), pitches_follow_gate(),
  claim_producer(text, text), release_producer(text), add_pitch(text, text, text, text, text, text, text, text, text, text, text),
  update_pitch(uuid, text, text, text, text), delete_pitch(uuid), pick_pitch(uuid, text, text, text), unpick_pitch(uuid),
  set_follow_answers(uuid, text, text, text, text),
  spike_pitch(uuid, text), unspike_pitch(uuid), set_story_format(uuid, text), set_story_reporter(uuid, text),
  start_conference(text), clear_producer(text), set_pitch_note(uuid, text), admin_conference(text[], boolean),
  is_admin(), require_admin(), random_code(),
  create_newsroom(text, text), set_newsroom_code(text, text, boolean),
  rename_newsroom(text, text), delete_newsroom(text), remove_newsroom_members(text),
  set_cuez_target(text, text, text, text, text, boolean, integer), admin_newsrooms()
from public, anon, authenticated;

-- Signed-in browsers (anonymous students and the admin page alike).
-- is_member must stay callable because the policies use it. The helpers
-- (member_story, locked_by_other, ...) are internal and not granted.
grant execute on function
  is_member(text), code_hash(text), my_newsrooms(), join_newsroom(text),
  create_story(text, uuid, jsonb), delete_story(text, uuid), move_story(text, text, text),
  restore_story(text, uuid, int), save_story(uuid, jsonb, int),
  lock_story(uuid, text, text), take_lock(uuid, text, text), renew_lock(uuid, text), unlock_story(uuid, text),
  save_slug(uuid, text, text), set_story_status(uuid, text), set_story_floated(uuid, boolean),
  mark_story_not_sent(uuid),
  claim_producer(text, text), release_producer(text), add_pitch(text, text, text, text, text, text, text, text, text, text, text),
  update_pitch(uuid, text, text, text, text), delete_pitch(uuid), pick_pitch(uuid, text, text, text), unpick_pitch(uuid),
  set_follow_answers(uuid, text, text, text, text),
  spike_pitch(uuid, text), unspike_pitch(uuid), set_story_format(uuid, text), set_story_reporter(uuid, text)
to authenticated;

-- Admin functions: callable when signed in, but each one checks require_admin().
grant execute on function
  is_admin(), create_newsroom(text, text), set_newsroom_code(text, text, boolean),
  rename_newsroom(text, text), delete_newsroom(text), remove_newsroom_members(text),
  set_cuez_target(text, text, text, text, text, boolean, integer), admin_newsrooms(),
  start_conference(text), clear_producer(text), set_pitch_note(uuid, text), admin_conference(text[], boolean)
to authenticated;

-- The send-to-cuez function only.
grant execute on function claim_cuez_send(text, int) to service_role;

-- ── Personal admin newsroom folders ────────────────────────────────────

create table if not exists admin_folders (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  name text not null check (length(trim(name)) between 1 and 60),
  unique (id, user_id)
);
create unique index if not exists admin_folders_unique_name on admin_folders(user_id, lower(trim(name)));
create table if not exists admin_folder_newsrooms (
  user_id uuid not null references auth.users(id) on delete cascade,
  bulletin_id text not null references bulletins(id) on delete cascade,
  folder_id uuid not null,
  primary key (user_id, bulletin_id),
  foreign key (folder_id, user_id) references admin_folders(id, user_id) on delete cascade
);
alter table admin_folders enable row level security;
alter table admin_folder_newsrooms enable row level security;
revoke all on admin_folders, admin_folder_newsrooms from public, anon, authenticated;

create or replace function get_admin_folders()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
    'id', f.id, 'name', f.name, 'newsroom_ids', coalesce((
      select jsonb_agg(n.bulletin_id order by n.bulletin_id) from admin_folder_newsrooms n
      where n.folder_id = f.id and n.user_id = auth.uid()), '[]'::jsonb)
  ) order by lower(f.name), f.id) from admin_folders f where f.user_id = auth.uid()), '[]'::jsonb);
end;
$$;

create or replace function save_admin_folder(p_name text, p_folder_id uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_name text := trim(coalesce(p_name, ''));
begin
  if not is_admin() then raise exception 'Admins only.'; end if;
  perform pg_advisory_xact_lock(hashtext('moira:admin-folders'), hashtext(auth.uid()::text));
  if length(v_name) not between 1 and 60 then raise exception 'Folder names need 1 to 60 characters.'; end if;
  if exists (select 1 from admin_folders where user_id = auth.uid() and lower(trim(name)) = lower(v_name)
             and (p_folder_id is null or id <> p_folder_id)) then
    raise exception 'You already have a folder with that name.';
  end if;
  if p_folder_id is null then
    insert into admin_folders(user_id, name) values (auth.uid(), v_name) returning id into v_id;
  else
    update admin_folders set name = v_name where id = p_folder_id and user_id = auth.uid() returning id into v_id;
    if not found then raise exception 'Folder unavailable. Refresh the list.'; end if;
  end if;
  return v_id;
end;
$$;

create or replace function move_admin_newsrooms(p_newsroom_ids text[], p_folder_id uuid default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only.'; end if;
  perform pg_advisory_xact_lock(hashtext('moira:admin-folders'), hashtext(auth.uid()::text));
  if p_folder_id is not null and not exists (select 1 from admin_folders where id = p_folder_id and user_id = auth.uid()) then
    raise exception 'Folder unavailable. Refresh the list.';
  end if;
  if coalesce(cardinality(p_newsroom_ids), 0) = 0 then raise exception 'Choose at least one newsroom.'; end if;
  if exists (select 1 from unnest(p_newsroom_ids) n(id) where n.id is null or not exists
             (select 1 from bulletins b where b.id = n.id)) then
    raise exception 'A newsroom no longer exists. Refresh the list.';
  end if;
  if p_folder_id is null then
    delete from admin_folder_newsrooms where user_id = auth.uid() and bulletin_id = any(p_newsroom_ids);
  else
    insert into admin_folder_newsrooms(user_id, bulletin_id, folder_id)
      select auth.uid(), id, p_folder_id from (select distinct unnest(p_newsroom_ids) id) chosen
    on conflict (user_id, bulletin_id) do update set folder_id = excluded.folder_id;
  end if;
end;
$$;

create or replace function delete_admin_folder(p_folder_id uuid)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only.'; end if;
  perform pg_advisory_xact_lock(hashtext('moira:admin-folders'), hashtext(auth.uid()::text));
  -- Cascades only the organisation entries; newsrooms become Unfiled.
  delete from admin_folders where id = p_folder_id and user_id = auth.uid();
  if not found then raise exception 'Folder unavailable. Refresh the list.'; end if;
end;
$$;

revoke execute on function get_admin_folders(), save_admin_folder(text, uuid),
  move_admin_newsrooms(text[], uuid), delete_admin_folder(uuid) from public, anon, authenticated;
grant execute on function get_admin_folders(), save_admin_folder(text, uuid),
  move_admin_newsrooms(text[], uuid), delete_admin_folder(uuid) to authenticated;


-- ── Live EP broadcast alerts ──────────────────────────────────────────
alter table bulletins add column if not exists ep_alert_text text;
alter table bulletins add column if not exists ep_alert_at timestamptz;

create or replace function tutor_send_alert(p_newsroom_ids text[], p_message text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not (is_admin() or is_tutor()) then raise exception 'Staff access required.'; end if;
  if coalesce(cardinality(p_newsroom_ids), 0) = 0 then
    raise exception 'Select at least one newsroom.';
  end if;
  if exists (select 1 from unnest(p_newsroom_ids) as requested(id)
             where id is null or not can_tutor_newsroom(id)
               or not exists (select 1 from bulletins b where b.id = requested.id)) then
    raise exception 'One or more newsrooms are unavailable. Refresh your newsroom list.';
  end if;
  if nullif(trim(p_message), '') is null then raise exception 'Enter an alert message.'; end if;
  update bulletins set ep_alert_text = left(trim(p_message), 240), ep_alert_at = now()
  where id = any(p_newsroom_ids);
end;
$$;
revoke execute on function tutor_send_alert(text[], text) from public, anon, authenticated;
grant execute on function tutor_send_alert(text[], text) to authenticated;


-- ── EP feedback on the running order and stories ──────────────────────
-- One row per comment. No story means feedback on the running order as a whole.
-- Like pitches, feedback belongs to a conference: a new conference clears it
-- from the desk and the report, but the rows are kept.
create table if not exists ep_feedback (
  id             uuid primary key default gen_random_uuid(),
  bulletin_id    text not null references bulletins(id) on delete cascade,
  conference_id  uuid not null,
  -- No foreign key: a deleted story can be restored, and its feedback with it.
  story_id       uuid,
  story_slug     text,                       -- the slug when written, for removed stories
  quote          text,                       -- the passage of script it refers to
  body           text not null,
  created_by     uuid,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);
create index if not exists ep_feedback_conference_idx on ep_feedback(bulletin_id, conference_id, created_at);

-- Members can read their newsroom's feedback. All writes go through functions.
alter table ep_feedback enable row level security;
drop policy if exists members_read on ep_feedback;
create policy members_read on ep_feedback for select using (is_member(bulletin_id));
revoke all on ep_feedback from anon, authenticated;
grant select on ep_feedback to authenticated;

do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'ep_feedback'
  ) then
    alter publication supabase_realtime add table ep_feedback;
  end if;
end $$;

-- Add (no id) or change (id) a comment. Any staff member assigned to the
-- newsroom may change any comment from its current conference.
create or replace function tutor_save_feedback(p_feedback_id uuid, p_newsroom_id text, p_story_id uuid, p_quote text, p_body text)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v_body text := nullif(left(trim(coalesce(p_body, '')), 2000), '');
  v_quote text := nullif(left(trim(coalesce(p_quote, '')), 500), '');
  v ep_feedback;
  v_id uuid;
  v_slug text;
begin
  if not (is_admin() or is_tutor()) then raise exception 'Staff access required.'; end if;
  if v_body is null then raise exception 'Write some feedback first.'; end if;
  if p_feedback_id is not null then
    select * into v from ep_feedback where id = p_feedback_id for update;
    if not found or not can_tutor_newsroom(v.bulletin_id) then raise exception 'Feedback unavailable.'; end if;
    if not exists (select 1 from bulletins where id = v.bulletin_id and conference_id = v.conference_id) then
      raise exception 'This feedback is from an earlier conference, so it can''t be changed.';
    end if;
    update ep_feedback set body = v_body, quote = case when v.story_id is null then null else v_quote end, updated_at = now()
    where id = p_feedback_id;
    return p_feedback_id;
  end if;
  if p_newsroom_id is null or not can_tutor_newsroom(p_newsroom_id)
     or not exists (select 1 from bulletins where id = p_newsroom_id) then
    raise exception 'Newsroom unavailable.';
  end if;
  if p_story_id is not null then
    select slug into v_slug from stories where id = p_story_id and bulletin_id = p_newsroom_id;
    if not found then raise exception 'That story is no longer in this running order. Refresh and try again.'; end if;
  end if;
  insert into ep_feedback (bulletin_id, conference_id, story_id, story_slug, quote, body, created_by)
  values (p_newsroom_id, current_conference(p_newsroom_id), p_story_id, v_slug,
          case when p_story_id is null then null else v_quote end, v_body, auth.uid())
  returning id into v_id;
  return v_id;
end;
$$;

create or replace function tutor_delete_feedback(p_feedback_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare v ep_feedback;
begin
  if not (is_admin() or is_tutor()) then raise exception 'Staff access required.'; end if;
  select * into v from ep_feedback where id = p_feedback_id for update;
  if not found or not can_tutor_newsroom(v.bulletin_id) then raise exception 'Feedback unavailable.'; end if;
  if not exists (select 1 from bulletins where id = v.bulletin_id and conference_id = v.conference_id) then
    raise exception 'This feedback is from an earlier conference, so it can''t be changed.';
  end if;
  delete from ep_feedback where id = p_feedback_id;
end;
$$;

revoke execute on function tutor_save_feedback(uuid, text, uuid, text, text), tutor_delete_feedback(uuid) from public, anon, authenticated;
grant execute on function tutor_save_feedback(uuid, text, uuid, text, text), tutor_delete_feedback(uuid) to authenticated;


-- ── Admin resets: clear a running order, or reset a whole newsroom ──────

-- Empty the running order: every story goes (Undo copies too), leaving just
-- END OF PROGRAMME. Picked pitches in the current conference return to the
-- board as undecided, since their stories are gone. Anything already in Cuez
-- stays there. Refused while a Cuez send is in progress.
create or replace function clear_running_order(p_newsroom_id text)
returns integer language plpgsql security definer set search_path = public as $$
declare
  v_sending timestamptz;
  v_conf uuid;
  v_count int;
begin
  perform require_admin();
  select cuez_sending_at, conference_id into v_sending, v_conf from bulletins where id = p_newsroom_id for update;
  if not found then raise exception 'No newsroom with the id %.', p_newsroom_id; end if;
  if v_sending is not null and v_sending > now() - interval '120 seconds' then
    raise exception 'A Cuez send is in progress. Try again in a couple of minutes.';
  end if;
  delete from stories where bulletin_id = p_newsroom_id and type is distinct from 'segment';
  get diagnostics v_count = row_count;
  delete from stories where bulletin_id = p_newsroom_id;
  delete from deleted_stories where bulletin_id = p_newsroom_id;
  update pitches set status = 'pitched', story_id = null, decided_at = null
  where bulletin_id = p_newsroom_id and conference_id = v_conf and status = 'picked';
  update bulletins set order_ids = '["marker-line"]'::jsonb, updated_at = now() where id = p_newsroom_id;
  return v_count;
end;
$$;

-- The reset itself, with no access check: only reset_newsroom (admins) and
-- tutor_reset_newsroom (assigned staff) call it, and it isn't granted.
create or replace function reset_newsroom_now(p_newsroom_id text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_sending timestamptz;
begin
  select cuez_sending_at into v_sending from bulletins where id = p_newsroom_id for update;
  if not found then raise exception 'No newsroom with the id %.', p_newsroom_id; end if;
  if v_sending is not null and v_sending > now() - interval '120 seconds' then
    raise exception 'A Cuez send is in progress. Try again in a couple of minutes.';
  end if;
  delete from stories where bulletin_id = p_newsroom_id;
  delete from deleted_stories where bulletin_id = p_newsroom_id;
  delete from newsroom_members where bulletin_id = p_newsroom_id;
  update bulletins set order_ids = '["marker-line"]'::jsonb,
                       conference_id = gen_random_uuid(), conference_started_at = now(),
                       producer_user = null, producer_name = null, producer_since = null,
                       ep_alert_text = null, ep_alert_at = null, updated_at = now()
  where id = p_newsroom_id;
end;
$$;

-- Ready the newsroom for a new group: a new conference with no producer, an
-- empty running order, no members and no EP alert. The name, join codes,
-- tutors, folder and Cuez target stay. Earlier pitches and EP feedback stay
-- in the database but drop out of the board and the report.
create or replace function reset_newsroom(p_newsroom_id text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform require_admin();
  perform reset_newsroom_now(p_newsroom_id);
end;
$$;

-- The same, for staff assigned to the newsroom.
create or replace function tutor_reset_newsroom(p_newsroom_id text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not (is_admin() or is_tutor()) then raise exception 'Staff access required.'; end if;
  if p_newsroom_id is null or not can_tutor_newsroom(p_newsroom_id)
     or not exists (select 1 from bulletins where id = p_newsroom_id) then
    raise exception 'Newsroom unavailable. Refresh your newsroom list.';
  end if;
  perform reset_newsroom_now(p_newsroom_id);
end;
$$;

revoke execute on function clear_running_order(text), reset_newsroom_now(text), reset_newsroom(text), tutor_reset_newsroom(text) from public, anon, authenticated;
grant execute on function clear_running_order(text), reset_newsroom(text), tutor_reset_newsroom(text) to authenticated;

-- ==========================================================================
-- SOCIAL NEWSROOMS (also supabase/migrations/20261121_social_newsrooms.sql)
-- ==========================================================================
-- Social newsrooms. Each newsroom is either 'tv' (the running order that goes
-- to Cuez) or 'social' (a social media bulletin, planned shot by shot). The
-- type is chosen by an admin when the newsroom is created and never changes:
-- browsers can't write it (their column grant on bulletins is formats and
-- target_duration only), no function changes it, and a reset keeps it.
--
-- A social newsroom:
--   * starts, and restarts after a reset, with INTRO and OUTRO (ONCAM);
--   * puts new stories, picked or added, before a closing ONCAM item;
--   * keeps each story's sections (what's said, the picture, on-screen text,
--     clip length) and its shots (where the pictures come from, and credits)
--     in two jsonb columns. The page also saves the sections as an ordinary
--     script, so the prompters, reports and EP wall need no changes;
--   * never sends to Cuez (set_cuez_target refuses, and so does send-to-cuez).
--
-- Existing newsrooms are all 'tv'. To make existing ones social, once, in the
-- SQL Editor (the only way to change a newsroom's type), then reset them from
-- the admin page so each starts from INTRO and OUTRO:
--   update bulletins set kind = 'social', formats = '["OOV/CLIP", "ONCAM"]'
--   where name ~ '^Group [0-9]+$';
-- Safe to run more than once.

alter table bulletins add column if not exists kind text not null default 'tv';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'bulletins_kind_check') then
    alter table bulletins add constraint bulletins_kind_check check (kind in ('tv', 'social'));
  end if;
end $$;
alter table stories add column if not exists sections jsonb;  -- social: [{title, says, treatment, onscreen, clip}]
alter table stories add column if not exists shots    jsonb;  -- social: {a: {source, link, ...}, b: {...}}

-- Social story data: a list of sections and a shots object, kept to a sensible size.
create or replace function check_social_values(p_sections jsonb, p_shots jsonb)
returns void language plpgsql immutable as $$
begin
  if p_sections is not null and (jsonb_typeof(p_sections) <> 'array' or jsonb_array_length(p_sections) > 20
     or exists (select 1 from jsonb_array_elements(p_sections) e where jsonb_typeof(e) <> 'object')) then
    raise exception 'A story can have up to 20 sections.';
  end if;
  if p_shots is not null and jsonb_typeof(p_shots) <> 'object' then
    raise exception 'Unknown shot details.';
  end if;
  if octet_length(coalesce(p_sections::text, '')) + octet_length(coalesce(p_shots::text, '')) > 100000 then
    raise exception 'This story is too long to save.';
  end if;
end;
$$;

-- Where a new story goes in the running order. TV: just above END OF
-- PROGRAMME. Social: also above a closing ONCAM item (the outro), if there is one.
create or replace function rundown_insert(p_bulletin_id text, p_order text[], p_id text)
returns text[] language plpgsql stable security definer set search_path = public as $$
declare
  v_idx int := array_position(p_order, 'marker-line');
  v_last text;
begin
  if v_idx is null then
    p_order := p_order || 'marker-line'::text;
    v_idx := array_length(p_order, 1);
  end if;
  if (select kind from bulletins where id = p_bulletin_id) = 'social' and v_idx > 1 then
    v_last := p_order[v_idx - 1];
    if exists (select 1 from stories s where s.id::text = v_last and s.bulletin_id = p_bulletin_id
               and upper(s.format) = 'ONCAM' and s.type is distinct from 'segment') then
      v_idx := v_idx - 1;
    end if;
  end if;
  return p_order[1:v_idx - 1] || p_id || p_order[v_idx:];
end;
$$;

-- A social newsroom's starting running order: INTRO and OUTRO, both ONCAM.
-- Returns the new order_ids. Internal: called by create_newsroom and the reset.
create or replace function social_template(p_bulletin_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_intro uuid := gen_random_uuid();
  v_outro uuid := gen_random_uuid();
  v_section jsonb := jsonb_build_object('title', '', 'says', '', 'treatment', 'presenter', 'onscreen', '', 'clip', '');
begin
  insert into stories (id, bulletin_id, slug, format, sections) values
    (v_intro, p_bulletin_id, 'INTRO', 'ONCAM', jsonb_build_array(v_section || jsonb_build_object('title', 'Welcome'))),
    (v_outro, p_bulletin_id, 'OUTRO', 'ONCAM', jsonb_build_array(v_section || jsonb_build_object('title', 'Sign-off')));
  return jsonb_build_array(v_intro::text, v_outro::text, 'marker-line');
end;
$$;

create or replace function create_story(p_bulletin_id text, p_story_id uuid, p_story jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_order text[];
begin
  if not is_member(p_bulletin_id) then
    raise exception 'Bulletin missing';
  end if;
  select array(select jsonb_array_elements_text(order_ids)) into v_order
  from bulletins where id = p_bulletin_id for update;
  if v_order is null then
    raise exception 'Bulletin missing';
  end if;
  perform check_story_values(p_story->>'completed', p_story->>'type');
  perform check_social_values(nullif(p_story->'sections', 'null'::jsonb), nullif(p_story->'shots', 'null'::jsonb));

  insert into stories (id, bulletin_id, slug, script, format, presenter, reporter, duration, completed, is_floated, type, rev, sections, shots)
  values (
    p_story_id, p_bulletin_id,
    coalesce(p_story->>'slug', ''), coalesce(p_story->>'script', ''), coalesce(p_story->>'format', ''),
    coalesce(p_story->>'presenter', ''), coalesce(p_story->>'reporter', ''),
    coalesce((p_story->>'duration')::int, 0), p_story->>'completed',
    coalesce((p_story->>'is_floated')::boolean, false), p_story->>'type', 1,
    nullif(p_story->'sections', 'null'::jsonb), nullif(p_story->'shots', 'null'::jsonb)
  );
  update bulletins set order_ids = to_jsonb(rundown_insert(p_bulletin_id, v_order, p_story_id::text)), updated_at = now()
  where id = p_bulletin_id;
end;
$$;

create or replace function save_story(p_story_id uuid, p_data jsonb, p_expected_rev int)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_row stories;
  v_sections jsonb;
  v_shots jsonb;
begin
  v_row := member_story(p_story_id);
  if v_row.rev <> p_expected_rev then
    return jsonb_build_object('status', 'conflict', 'server', to_jsonb(v_row));
  end if;
  if locked_by_other(v_row) then
    raise exception '% is editing this story now. Copy your text somewhere safe, then try again when they''ve finished.', coalesce(v_row.locked_by_name, 'Someone else');
  end if;
  perform check_story_values(coalesce(p_data->>'completed', v_row.completed), coalesce(p_data->>'type', v_row.type));
  v_sections := case when p_data ? 'sections' then nullif(p_data->'sections', 'null'::jsonb) else v_row.sections end;
  v_shots    := case when p_data ? 'shots'    then nullif(p_data->'shots', 'null'::jsonb)    else v_row.shots end;
  perform check_social_values(v_sections, v_shots);

  update stories set
    slug = coalesce(p_data->>'slug', slug),
    script = coalesce(p_data->>'script', script),
    format = coalesce(p_data->>'format', format),
    presenter = coalesce(p_data->>'presenter', presenter),
    reporter = coalesce(p_data->>'reporter', reporter),
    duration = coalesce((p_data->>'duration')::int, duration),
    completed = coalesce(p_data->>'completed', completed),
    is_floated = coalesce((p_data->>'is_floated')::boolean, is_floated),
    type = coalesce(p_data->>'type', type),
    sections = v_sections,
    shots = v_shots,
    rev = v_row.rev + 1,
    locked_by_session = null, locked_by_name = null, locked_at = null, locked_by_user = null
  where id = p_story_id;

  return jsonb_build_object('status', 'ok');
end;
$$;

-- As before, but the story goes where rundown_insert says (above a social outro).
create or replace function pick_pitch(p_pitch_id uuid, p_follow_when text default null,
                                      p_follow_origin text default null, p_follow_angle text default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v pitches;
  v_story uuid := gen_random_uuid();
  v_order text[];
  v_format text;
  v_missing text;
  v_note text;
begin
  v := member_pitch(p_pitch_id);
  perform require_producer(v.bulletin_id);
  if v.status = 'picked' then
    raise exception 'Already picked.';
  end if;
  if is_follow_source(v.source) then
    if p_follow_when   is not null then v.follow_when   := one_line(p_follow_when, 300); end if;
    if p_follow_origin is not null then v.follow_origin := one_line(p_follow_origin, 300); end if;
    if p_follow_angle  is not null then v.follow_angle  := one_line(p_follow_angle, 500); end if;
    v_missing := follow_missing(v.follow_when, v.follow_origin, v.follow_angle);
    if v_missing is not null then
      raise exception 'Follow-up pitch needs: %.', v_missing;
    end if;
    v_note := follow_note(v);
  end if;
  select array(select jsonb_array_elements_text(order_ids)), coalesce(nullif(v.format, ''), formats->>0, 'READ')
    into v_order, v_format
  from bulletins where id = v.bulletin_id for update;

  insert into stories (id, bulletin_id, slug, format, reporter, duration, rev, brief, pitched_by, pitch_id, source_url, script, script_seed)
  values (v_story, v.bulletin_id, upper(v.slug), v_format, left(coalesce(trim(v.pitched_by), ''), 60), 10, 1, nullif(v.angle, ''),
          nullif(v.pitched_by, ''), v.id, v.source_url, coalesce(v_note, ''), v_note);

  update bulletins set order_ids = to_jsonb(rundown_insert(v.bulletin_id, v_order, v_story::text)), updated_at = now()
  where id = v.bulletin_id;
  update pitches set status = 'picked', story_id = v_story, spike_reason = null, decided_at = now(),
                     follow_when = v.follow_when, follow_origin = v.follow_origin, follow_angle = v.follow_angle
  where id = p_pitch_id;
  return v_story;
end;
$$;

-- create_newsroom with the newsroom's type ('tv' or 'social'). Its arguments
-- have no defaults, so it never competes with the two-argument version below,
-- which stays (an older migration recreates it) and makes a TV newsroom.
create or replace function create_newsroom(p_name text, p_code text, p_kind text)
returns table (newsroom_id text, join_code text)
language plpgsql security definer set search_path = public as $$
declare
  v_id text := 'bulletin-' || trim(both '-' from regexp_replace(lower(coalesce(p_name, '')), '[^a-z0-9]+', '-', 'g'));
  v_code text := coalesce(nullif(trim(p_code), ''), random_code());
  v_kind text := lower(coalesce(nullif(trim(p_kind), ''), 'tv'));
  v_story uuid := gen_random_uuid();
begin
  perform require_admin();
  perform pg_advisory_xact_lock(hashtext('moira-desk:codes'));
  if v_id = 'bulletin-' then
    raise exception 'Give the newsroom a name.';
  end if;
  if v_kind not in ('tv', 'social') then
    raise exception 'A newsroom is either TV or Social.';
  end if;
  if exists (select 1 from bulletins b where b.id = v_id) then
    raise exception 'A newsroom with the id % already exists.', v_id;
  end if;
  if length(regexp_replace(upper(v_code), '[^A-Z0-9]', '', 'g')) < 6 then
    raise exception 'Codes need at least 6 letters or numbers.';
  end if;
  if exists (select 1 from newsroom_codes c where c.code_hash = code_hash(v_code)) or exists (select 1 from tutor_join_codes c where c.code_hash = code_hash(v_code)) then
    raise exception 'That code is already used by another newsroom.';
  end if;

  if v_kind = 'social' then
    insert into bulletins (id, name, kind, formats, order_ids) values (v_id, trim(p_name), 'social', '["OOV/CLIP", "ONCAM"]'::jsonb, '["marker-line"]'::jsonb);
    update bulletins set order_ids = social_template(v_id) where id = v_id;
  else
    insert into bulletins (id, name, order_ids) values (v_id, trim(p_name), jsonb_build_array(v_story::text, 'marker-line'));
    insert into stories (id, bulletin_id, slug, script, format, duration)
    values (v_story, v_id, 'TOP STORY', 'Good evening. Welcome to the news from ' || trim(p_name) || '...', 'OVO', 30);
  end if;
  insert into newsroom_codes (bulletin_id, code_hash) values (v_id, code_hash(v_code));
  return query select v_id, v_code;
end;
$$;

create or replace function create_newsroom(p_name text, p_code text default null)
returns table (newsroom_id text, join_code text)
language sql security definer set search_path = public as $$
  select * from create_newsroom(p_name, p_code, 'tv');
$$;

-- A reset keeps the type; a social newsroom gets its INTRO and OUTRO back.
create or replace function reset_newsroom_now(p_newsroom_id text)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_sending timestamptz;
  v_kind text;
begin
  select cuez_sending_at, kind into v_sending, v_kind from bulletins where id = p_newsroom_id for update;
  if not found then raise exception 'No newsroom with the id %.', p_newsroom_id; end if;
  if v_sending is not null and v_sending > now() - interval '120 seconds' then
    raise exception 'A Cuez send is in progress. Try again in a couple of minutes.';
  end if;
  delete from stories where bulletin_id = p_newsroom_id;
  delete from deleted_stories where bulletin_id = p_newsroom_id;
  delete from newsroom_members where bulletin_id = p_newsroom_id;
  update bulletins set order_ids = case when v_kind = 'social' then social_template(p_newsroom_id) else '["marker-line"]'::jsonb end,
                       conference_id = gen_random_uuid(), conference_started_at = now(),
                       producer_user = null, producer_name = null, producer_since = null,
                       ep_alert_text = null, ep_alert_at = null, updated_at = now()
  where id = p_newsroom_id;
end;
$$;

-- Social newsrooms don't send to Cuez, so they can't be given a target.
create or replace function set_cuez_target(
  p_newsroom_id text, p_episode_id text, p_episode_title text,
  p_part_uid text, p_part_title text, p_clear_sent boolean default false,
  p_read_speed integer default null)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_uuid text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
begin
  perform require_admin();
  if p_episode_id is not null and (select kind from bulletins where id = p_newsroom_id) = 'social' then
    raise exception 'Social newsrooms don''t send to Cuez.';
  end if;
  if (p_episode_id is null) <> (p_part_uid is null) then
    raise exception 'Set both the episode and the part, or neither.';
  end if;
  if p_episode_id is not null and (p_episode_id !~* v_uuid or p_part_uid !~* v_uuid) then
    raise exception 'Episode and part must be Cuez IDs.';
  end if;
  update bulletins set
    cuez_episode_id = lower(p_episode_id), cuez_episode_title = p_episode_title,
    cuez_part_uid = lower(p_part_uid), cuez_part_title = p_part_title,
    cuez_read_speed = case when p_read_speed between 60 and 400 then p_read_speed else cuez_read_speed end,
    updated_at = now()
  where id = p_newsroom_id;
  if p_clear_sent then
    update stories set cuez_item_uid = null, cuez_sent_at = null, cuez_sent_rev = null, cuez_item_number = null,
                       cuez_pending_uid = null, cuez_pending_at = null, cuez_pending_rev = null, cuez_pending_plan = null
    where bulletin_id = p_newsroom_id and (cuez_item_uid is not null or cuez_pending_uid is not null);
  end if;
end;
$$;

-- The admin list shows each newsroom's type.
drop function if exists admin_newsrooms();
create or replace function admin_newsrooms()
returns table (
  newsroom_id text, name text, members bigint, stories bigint, sent_stories bigint,
  has_code boolean, code_updated_at timestamptz,
  cuez_episode_id text, cuez_episode_title text, cuez_part_uid text, cuez_part_title text,
  created_at timestamptz,
  producer_name text, conference_started_at timestamptz, pitches bigint, picked bigint, kind text)
language plpgsql stable security definer set search_path = public as $$
begin
  perform require_admin();
  return query
    select b.id, coalesce(b.name, b.id),
           (select count(*) from newsroom_members m where m.bulletin_id = b.id),
           (select count(*) from stories s where s.bulletin_id = b.id and s.type is distinct from 'segment'),
           (select count(*) from stories s where s.bulletin_id = b.id and s.cuez_item_uid is not null),
           c.bulletin_id is not null, c.updated_at,
           b.cuez_episode_id, b.cuez_episode_title, b.cuez_part_uid, b.cuez_part_title, b.created_at,
           b.producer_name, b.conference_started_at,
           (select count(*) from pitches p where p.bulletin_id = b.id and p.conference_id = b.conference_id),
           (select count(*) from pitches p where p.bulletin_id = b.id and p.conference_id = b.conference_id and p.status = 'picked'),
           b.kind
    from bulletins b left join newsroom_codes c on c.bulletin_id = b.id
    order by b.created_at desc;
end;
$$;

revoke execute on function check_social_values(jsonb, jsonb), rundown_insert(text, text[], text), social_template(text),
  create_newsroom(text, text, text), create_newsroom(text, text), admin_newsrooms() from public, anon, authenticated;
grant execute on function create_newsroom(text, text, text), create_newsroom(text, text), admin_newsrooms() to authenticated;


-- ==========================================================================
-- RUNNING ORDER JOURNEY (also in supabase-schema.sql)
-- ==========================================================================
-- An append-only log of the editorial decisions that shape a TV newsroom's
-- running order, from conference to TX, for the debrief. Only the story a
-- student acted on gets an event; stories that shift as a knock-on don't.
-- Each event carries the order straight after it (stories only, split at the
-- line), so the report can place every story at every moment.
--
-- Events are written by triggers on bulletins.order_ids and stories.duration,
-- so every path that changes the running order is covered. A failed log
-- write is caught and skipped: it never blocks the action itself. The table
-- is not in the realtime publication and browsers can't read it directly.
--
-- Zones: 'above' the line (timed, sent to Cuez), 'below' (reserves: kept in
-- order, not timed, not sent), 'dropped' (taken out of the running order).
-- Positions are 1-based within a zone and count stories only, not segments.
-- actor_label is the newsroom and a role, never a person's name.

create table if not exists rundown_events (
  id                 bigint generated always as identity primary key,
  bulletin_id        text not null references bulletins(id) on delete cascade,
  conference_id      uuid not null,
  story_id           uuid not null,                 -- no foreign key: stories are deleted, events stay
  story_slug         text not null default '',
  event_type         text not null check (event_type in ('entered', 'added', 'moved', 'held', 'recalled', 'dropped', 'retimed')),
  from_zone          text check (from_zone in ('above', 'below', 'dropped')),
  from_pos           integer,
  to_zone            text check (to_zone in ('above', 'below', 'dropped')),
  to_pos             integer,
  duration_secs      integer,
  reason             text check (reason is null or char_length(reason) <= 200),
  caused_by_event_id bigint references rundown_events(id) on delete set null,  -- reserved: knock-ons are derived from order_after
  actor_label        text not null default '',
  order_after        jsonb not null default '{"above": [], "below": []}',
  created_at         timestamptz not null default now()
);
create index if not exists rundown_events_conference_idx on rundown_events(bulletin_id, conference_id, id);
create index if not exists rundown_events_story_idx on rundown_events(story_id, id);
alter table rundown_events enable row level security;  -- no policies: read through rundown_journey only
revoke all on rundown_events from public, anon, authenticated;

-- The running order's stories, split at the line: {"above": [ids], "below": [ids]}.
-- Segments and the line itself are left out. An id whose story has just been
-- deleted counts as a story unless its kept copy says it was a segment.
create or replace function rundown_zones(p_bulletin_id text, p_order text[])
returns jsonb language sql stable security definer set search_path = public as $$
  with o as (
    select t.id, t.ord from unnest(p_order) with ordinality as t(id, ord)
  ), line as (
    select coalesce((select min(ord) from o where id = 'marker-line'), 9223372036854775807) as at
  ), s as (
    select o.id, o.ord, o.ord < line.at as above
    from o cross join line
    left join stories st on st.bulletin_id = p_bulletin_id and st.id::text = o.id
    left join deleted_stories d on d.bulletin_id = p_bulletin_id and d.id::text = o.id
    where o.id <> 'marker-line' and coalesce(st.type, d.row_data->>'type', '') <> 'segment'
  )
  select jsonb_build_object(
    'above', coalesce((select jsonb_agg(id order by ord) from s where above), '[]'::jsonb),
    'below', coalesce((select jsonb_agg(id order by ord) from s where not above), '[]'::jsonb));
$$;

-- Where a story sits in rundown_zones' result: zone and 1-based position, or nulls.
create or replace function rundown_place(p_zones jsonb, p_id text, out zone text, out pos integer)
language plpgsql immutable as $$
declare
  i bigint;
begin
  select t.ord into i from jsonb_array_elements_text(p_zones->'above') with ordinality as t(id, ord) where t.id = p_id;
  if i is not null then zone := 'above'; pos := i; return; end if;
  select t.ord into i from jsonb_array_elements_text(p_zones->'below') with ordinality as t(id, ord) where t.id = p_id;
  if i is not null then zone := 'below'; pos := i; end if;
end;
$$;

-- Write one event. The slug and duration come from the story, or from its
-- kept copy or earlier events once it has gone.
create or replace function rundown_log(b bulletins, p_story text, p_type text,
                                       p_from_zone text, p_from_pos int, p_to_zone text, p_to_pos int, p_zones jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare
  v_slug text;
  v_dur int;
begin
  select s.slug, s.duration into v_slug, v_dur from stories s where s.bulletin_id = b.id and s.id::text = p_story;
  if v_slug is null then
    select d.row_data->>'slug', (d.row_data->>'duration')::int into v_slug, v_dur
    from deleted_stories d where d.bulletin_id = b.id and d.id::text = p_story;
  end if;
  if v_slug is null then
    select e.story_slug, e.duration_secs into v_slug, v_dur from rundown_events e
    where e.bulletin_id = b.id and e.story_id::text = p_story order by e.id desc limit 1;
  end if;
  insert into rundown_events (bulletin_id, conference_id, story_id, story_slug, event_type,
                              from_zone, from_pos, to_zone, to_pos, duration_secs, actor_label, order_after)
  values (b.id, b.conference_id, p_story::uuid, coalesce(v_slug, ''), p_type,
          p_from_zone, p_from_pos, p_to_zone, p_to_pos, v_dur,
          coalesce(b.name, b.id) || ' · ' || case when auth.uid() is null then 'staff'
                                                  when auth.uid() = b.producer_user then 'producer' else 'desk' end,
          p_zones);
end;
$$;

-- After the running order changes: one event for the story acted on.
-- move_story names the item it moved (moira.acted_on), so swapping two
-- neighbours is logged against the one that was dragged.
create or replace function rundown_log_order()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_old text[];
  v_new text[];
  z_old jsonb;
  z_new jsonb;
  v_added text[];
  v_removed text[];
  v_acted text;
  v_id text;
  v_oz text; v_op int; v_nz text; v_np int;
  v_type text;
begin
  -- Social newsrooms, newsrooms with no conference yet, and resets aren't logged.
  if new.kind = 'social' or new.conference_id is null or new.conference_id is distinct from old.conference_id then
    return null;
  end if;
  begin
    v_old := array(select jsonb_array_elements_text(old.order_ids));
    v_new := array(select jsonb_array_elements_text(new.order_ids));
    v_added := array(select x from unnest(v_new) x where x <> 'marker-line' and not (x = any(v_old)));
    v_removed := array(select x from unnest(v_old) x where x <> 'marker-line' and not (x = any(v_new)));
    -- No editorial action adds or removes more than one item at once: an
    -- admin clearing the running order is housekeeping, not a decision.
    if cardinality(v_added) + cardinality(v_removed) > 1 then return null; end if;
    z_old := rundown_zones(new.id, v_old);
    z_new := rundown_zones(new.id, v_new);

    foreach v_id in array v_added loop
      select zone, pos into v_nz, v_np from rundown_place(z_new, v_id);
      continue when v_nz is null;  -- a segment
      -- Back from a delete (Undo) is a recall from the dropped lane.
      if (select e.to_zone from rundown_events e where e.bulletin_id = new.id and e.conference_id = new.conference_id
            and e.story_id::text = v_id order by e.id desc limit 1) = 'dropped' then
        perform rundown_log(new, v_id, 'recalled', 'dropped', null, v_nz, v_np, z_new);
      else
        v_type := case when exists (select 1 from stories s where s.id::text = v_id and s.pitch_id is not null)
                       then 'entered' else 'added' end;
        perform rundown_log(new, v_id, v_type, null, null, v_nz, v_np, z_new);
      end if;
    end loop;

    foreach v_id in array v_removed loop
      select zone, pos into v_oz, v_op from rundown_place(z_old, v_id);
      continue when v_oz is null;
      perform rundown_log(new, v_id, 'dropped', v_oz, v_op, 'dropped', null, z_new);
    end loop;

    if cardinality(v_added) = 0 and cardinality(v_removed) = 0 then
      v_acted := nullif(current_setting('moira.acted_on', true), '');
      if v_acted is null or v_acted = 'marker-line' then
        -- The line itself moved (from an older desk): each story it carried across.
        for v_id in select jsonb_array_elements_text(z_new->'above') union all select jsonb_array_elements_text(z_new->'below') loop
          select zone, pos into v_oz, v_op from rundown_place(z_old, v_id);
          select zone, pos into v_nz, v_np from rundown_place(z_new, v_id);
          if v_oz is distinct from v_nz then
            perform rundown_log(new, v_id, case when v_nz = 'below' then 'held' else 'recalled' end, v_oz, v_op, v_nz, v_np, z_new);
          end if;
        end loop;
      else
        select zone, pos into v_oz, v_op from rundown_place(z_old, v_acted);
        select zone, pos into v_nz, v_np from rundown_place(z_new, v_acted);
        if v_oz is not null and v_nz is not null and (v_oz <> v_nz or v_op <> v_np) then
          v_type := case when v_oz = 'above' and v_nz = 'below' then 'held'
                         when v_oz = 'below' and v_nz = 'above' then 'recalled' else 'moved' end;
          perform rundown_log(new, v_acted, v_type, v_oz, v_op, v_nz, v_np, z_new);
        end if;
      end if;
    end if;
  exception when others then
    raise warning 'Running order event not logged: % (%)', sqlerrm, sqlstate;
  end;
  return null;
end;
$$;

drop trigger if exists bulletins_rundown_log on bulletins;
create trigger bulletins_rundown_log after update of order_ids on bulletins
  for each row when (old.order_ids is distinct from new.order_ids) execute function rundown_log_order();

-- A story's duration changed: 'retimed', wherever it sits.
create or replace function rundown_log_duration()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  b bulletins;
  z jsonb;
  v_z text; v_p int;
begin
  begin
    select * into b from bulletins where id = new.bulletin_id;
    if b.kind = 'social' or b.conference_id is null or new.type is not distinct from 'segment' then return null; end if;
    z := rundown_zones(b.id, array(select jsonb_array_elements_text(b.order_ids)));
    select zone, pos into v_z, v_p from rundown_place(z, new.id::text);
    if v_z is null then return null; end if;
    perform rundown_log(b, new.id::text, 'retimed', v_z, v_p, v_z, v_p, z);
  exception when others then
    raise warning 'Running order event not logged: % (%)', sqlerrm, sqlstate;
  end;
  return null;
end;
$$;

drop trigger if exists stories_rundown_retimed on stories;
create trigger stories_rundown_retimed after update of duration on stories
  for each row when (old.duration is distinct from new.duration) execute function rundown_log_duration();

-- As before, but it names the item it moved for the event log.
create or replace function move_story(p_bulletin_id text, p_story_id text, p_before_id text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_order text[];
  v_idx int;
begin
  if not is_member(p_bulletin_id) then
    raise exception 'Bulletin missing';
  end if;
  select array(select jsonb_array_elements_text(order_ids)) into v_order
  from bulletins where id = p_bulletin_id for update;
  if v_order is null then
    raise exception 'Bulletin missing';
  end if;
  if array_position(v_order, p_story_id) is null then
    raise exception 'That item is no longer in the running order.';
  end if;
  v_order := array_remove(v_order, p_story_id);
  v_idx := case when p_before_id is null then null else array_position(v_order, p_before_id) end;
  if v_idx is null then
    v_order := v_order || p_story_id;
  else
    v_order := v_order[1:v_idx - 1] || p_story_id || v_order[v_idx:];
  end if;
  perform set_config('moira.acted_on', coalesce(p_story_id, ''), true);
  update bulletins set order_ids = to_jsonb(v_order), updated_at = now() where id = p_bulletin_id;
  perform set_config('moira.acted_on', '', true);
  return to_jsonb(v_order);
end;
$$;

-- Where a new story goes in the running order. TV: just above the line, or
-- at the end of the reserves when picked as a reserve. Social: also above a
-- closing ONCAM item (the outro), if there is one.
create or replace function rundown_insert(p_bulletin_id text, p_order text[], p_id text)
returns text[] language plpgsql stable security definer set search_path = public as $$
declare
  v_idx int := array_position(p_order, 'marker-line');
  v_last text;
  v_kind text := (select kind from bulletins where id = p_bulletin_id);
begin
  if v_idx is null then
    p_order := p_order || 'marker-line'::text;
    v_idx := array_length(p_order, 1);
  end if;
  if v_kind is distinct from 'social' and current_setting('moira.pick_reserve', true) = '1' then
    return p_order || p_id;
  end if;
  if v_kind = 'social' and v_idx > 1 then
    v_last := p_order[v_idx - 1];
    if exists (select 1 from stories s where s.id::text = v_last and s.bulletin_id = p_bulletin_id
               and upper(s.format) = 'ONCAM' and s.type is distinct from 'segment') then
      v_idx := v_idx - 1;
    end if;
  end if;
  return p_order[1:v_idx - 1] || p_id || p_order[v_idx:];
end;
$$;

-- Pick a pitch as an agreed reserve: it goes below the line, after any
-- reserves already there. Everything else is exactly as pick_pitch.
create or replace function pick_pitch_reserve(p_pitch_id uuid)
returns uuid language plpgsql security definer set search_path = public as $$
declare
  v uuid;
begin
  perform set_config('moira.pick_reserve', '1', true);
  v := pick_pitch(p_pitch_id);
  perform set_config('moira.pick_reserve', '', true);
  return v;
end;
$$;

-- "Why?" after holding or dropping a story: attached to that story's latest
-- event if it is a hold or a drop from the last ten minutes. Optional;
-- returns false when there's nothing to attach it to.
create or replace function set_rundown_reason(p_story_id uuid, p_reason text)
returns boolean language plpgsql security definer set search_path = public as $$
declare
  e rundown_events;
begin
  select * into e from rundown_events where story_id = p_story_id order by id desc limit 1;
  if not found or not is_member(e.bulletin_id) or e.event_type not in ('held', 'dropped')
     or e.created_at < now() - interval '10 minutes' then
    return false;
  end if;
  update rundown_events set reason = nullif(one_line(p_reason, 200), '') where id = e.id;
  return true;
end;
$$;

-- The current conference's events for each newsroom, for the report:
-- {newsroom_id: [event, ...]}, null for a social newsroom (not logged). Admins,
-- or staff assigned to every newsroom asked for.
create or replace function rundown_journey(p_newsroom_ids text[])
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then
    if not is_tutor() then raise exception 'Staff access required.'; end if;
    if exists (select 1 from unnest(p_newsroom_ids) id where id is null or not can_tutor_newsroom(id)) then
      raise exception 'One or more newsrooms are unavailable. Refresh your newsroom list.';
    end if;
  end if;
  return coalesce((
    select jsonb_object_agg(b.id, case when b.kind = 'social' then 'null'::jsonb else coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', e.id, 'story_id', e.story_id, 'story_slug', e.story_slug, 'event_type', e.event_type,
        'from_zone', e.from_zone, 'from_pos', e.from_pos, 'to_zone', e.to_zone, 'to_pos', e.to_pos,
        'duration_secs', e.duration_secs, 'reason', e.reason, 'actor_label', e.actor_label,
        'order_after', e.order_after, 'created_at', e.created_at
      ) order by e.id)
      from rundown_events e where e.bulletin_id = b.id and e.conference_id = b.conference_id), '[]'::jsonb) end)
    from bulletins b where b.id = any(p_newsroom_ids)), '{}'::jsonb);
end;
$$;

revoke execute on function rundown_zones(text, text[]), rundown_place(jsonb, text), rundown_log(bulletins, text, text, text, int, text, int, jsonb),
  rundown_log_order(), rundown_log_duration(), rundown_insert(text, text[], text) from public, anon, authenticated;
revoke execute on function pick_pitch_reserve(uuid), set_rundown_reason(uuid, text), rundown_journey(text[]) from public, anon;
grant execute on function pick_pitch_reserve(uuid), set_rundown_reason(uuid, text), rundown_journey(text[]) to authenticated;
