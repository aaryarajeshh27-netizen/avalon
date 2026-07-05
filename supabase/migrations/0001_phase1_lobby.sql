-- ============================================================
-- Avalon — Phase 1: Lobby
-- Tables: rooms, players
-- Room creation + joining happen via SECURITY DEFINER functions
-- so code generation and seat assignment are server-side and
-- race-free. Clients never INSERT into these tables directly.
-- ============================================================

create extension if not exists pgcrypto;

-- ---------- Tables ----------

create table public.rooms (
  id         uuid primary key default gen_random_uuid(),
  code       text not null unique,
  host_id    uuid not null references auth.users (id),
  status     text not null default 'lobby'
             check (status in ('lobby', 'in_game', 'finished')),
  created_at timestamptz not null default now()
);

create table public.players (
  id         uuid primary key default gen_random_uuid(),
  room_id    uuid not null references public.rooms (id) on delete cascade,
  user_id    uuid not null references auth.users (id),
  name       text not null check (char_length(trim(name)) between 1 and 24),
  seat_order int  not null,
  is_host    boolean not null default false,
  connected  boolean not null default true,
  created_at timestamptz not null default now(),
  unique (room_id, user_id),
  unique (room_id, seat_order)
);

-- Include full old row in realtime DELETE payloads
alter table public.players replica identity full;

-- ---------- Row Level Security ----------
-- Phase 1 note: nothing in rooms/players is secret (names, seats,
-- host flag), so signed-in users may read them. Secret data in
-- Phase 2 (roles, reveals) lives in separate tables with strict
-- per-player RLS.

alter table public.rooms   enable row level security;
alter table public.players enable row level security;

create policy "signed-in users can read rooms"
  on public.rooms for select to authenticated
  using (true);

create policy "host can update their room"
  on public.rooms for update to authenticated
  using (auth.uid() = host_id)
  with check (auth.uid() = host_id);

create policy "signed-in users can read players"
  on public.players for select to authenticated
  using (true);

create policy "players can update their own row"
  on public.players for update to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

create policy "players can remove themselves"
  on public.players for delete to authenticated
  using (auth.uid() = user_id);

-- No INSERT policies on purpose: inserts go through the functions below.

-- ---------- Functions ----------

-- Create a room with a unique 5-char code (no O/0/I/1) and seat the
-- caller as host.
create or replace function public.create_room(p_name text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_code   text;
  v_room   rooms;
  v_player players;
  v_i      int;
begin
  if auth.uid() is null then
    raise exception 'Not signed in';
  end if;
  if trim(coalesce(p_name, '')) = '' then
    raise exception 'Name is required';
  end if;

  loop
    v_code := '';
    for v_i in 1..5 loop
      v_code := v_code
        || substr(v_alphabet, 1 + floor(random() * length(v_alphabet))::int, 1);
    end loop;
    begin
      insert into rooms (code, host_id)
      values (v_code, auth.uid())
      returning * into v_room;
      exit;
    exception when unique_violation then
      -- code collision; try again
    end;
  end loop;

  insert into players (room_id, user_id, name, seat_order, is_host)
  values (v_room.id, auth.uid(), trim(p_name), 0, true)
  returning * into v_player;

  return json_build_object(
    'room',   row_to_json(v_room),
    'player', row_to_json(v_player)
  );
end;
$$;

-- Join a room by code. Rejoining players (same auth uid) are welcomed
-- back in any game status; new players may only join while the room
-- is in 'lobby' and below 10 players. The room row is locked to make
-- concurrent seat assignment safe.
create or replace function public.join_room(p_code text, p_name text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  v_room   rooms;
  v_player players;
  v_count  int;
  v_seat   int;
begin
  if auth.uid() is null then
    raise exception 'Not signed in';
  end if;

  select * into v_room
  from rooms
  where code = upper(trim(p_code))
  for update;

  if not found then
    raise exception 'No room with that code';
  end if;

  -- Rejoin path: already a member of this room
  select * into v_player
  from players
  where room_id = v_room.id and user_id = auth.uid();

  if found then
    update players
    set connected = true,
        name = coalesce(nullif(trim(p_name), ''), name)
    where id = v_player.id
    returning * into v_player;

    return json_build_object(
      'room',   row_to_json(v_room),
      'player', row_to_json(v_player)
    );
  end if;

  -- New-player path
  if v_room.status <> 'lobby' then
    raise exception 'That game has already started';
  end if;
  if trim(coalesce(p_name, '')) = '' then
    raise exception 'Name is required';
  end if;

  select count(*) into v_count from players where room_id = v_room.id;
  if v_count >= 10 then
    raise exception 'Room is full (10 players max)';
  end if;

  select coalesce(max(seat_order) + 1, 0) into v_seat
  from players where room_id = v_room.id;

  insert into players (room_id, user_id, name, seat_order, is_host)
  values (v_room.id, auth.uid(), trim(p_name), v_seat, false)
  returning * into v_player;

  return json_build_object(
    'room',   row_to_json(v_room),
    'player', row_to_json(v_player)
  );
end;
$$;

revoke all on function public.create_room(text) from public, anon;
revoke all on function public.join_room(text, text) from public, anon;
grant execute on function public.create_room(text) to authenticated;
grant execute on function public.join_room(text, text) to authenticated;

-- ---------- Realtime ----------
-- Broadcast row changes on these tables to subscribed clients
-- (postgres_changes respects the RLS SELECT policies above).

alter publication supabase_realtime add table public.rooms;
alter publication supabase_realtime add table public.players;
