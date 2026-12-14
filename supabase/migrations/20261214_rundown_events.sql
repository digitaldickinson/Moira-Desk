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
