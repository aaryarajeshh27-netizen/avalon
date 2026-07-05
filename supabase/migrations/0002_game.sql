-- ============================================================
-- Avalon — Phase 2 + 3: Roles, secrets, and the full game loop
-- All game logic runs server-side in SECURITY DEFINER functions.
-- Secrets (roles, reveals, votes, quest cards) are protected by
-- strict per-player RLS. Public state lives in game_state.
-- ============================================================

-- ---------- Tables ----------

create table public.roles (
  player_id uuid primary key references public.players (id) on delete cascade,
  room_id   uuid not null references public.rooms (id) on delete cascade,
  role      text not null check (role in
            ('merlin','percival','servant','assassin','morgana','mordred','oberon','minion')),
  team      text not null check (team in ('good','evil'))
);

create table public.player_reveals (
  player_id uuid primary key references public.players (id) on delete cascade,
  room_id   uuid not null references public.rooms (id) on delete cascade,
  user_id   uuid not null references auth.users (id),
  reveal    jsonb not null
);

create table public.game_state (
  room_id        uuid primary key references public.rooms (id) on delete cascade,
  phase          text not null check (phase in
                 ('propose','team_vote','quest','assassinate','finished')),
  current_quest  int  not null default 1,
  leader_seat    int  not null default 0,
  vote_track     int  not null default 0,
  proposal       jsonb,          -- [{player_id, name}] public once proposed
  votes_in       int  not null default 0,
  cards_in       int  not null default 0,
  last_vote      jsonb,          -- revealed breakdown of the last team vote
  quest_results  jsonb not null default '[]'::jsonb,
  options        jsonb not null default '{}'::jsonb,
  winner         text check (winner in ('good','evil')),
  win_reason     text,
  updated_at     timestamptz not null default now()
);

create table public.team_votes (
  room_id   uuid not null references public.rooms (id) on delete cascade,
  quest     int  not null,
  attempt   int  not null,
  player_id uuid not null references public.players (id) on delete cascade,
  approve   boolean not null,
  primary key (room_id, quest, attempt, player_id)
);

create table public.quest_cards (
  room_id   uuid not null references public.rooms (id) on delete cascade,
  quest     int  not null,
  player_id uuid not null references public.players (id) on delete cascade,
  success   boolean not null,
  primary key (room_id, quest, player_id)
);

-- ---------- RLS ----------

alter table public.roles          enable row level security;
alter table public.player_reveals enable row level security;
alter table public.game_state     enable row level security;
alter table public.team_votes     enable row level security;
alter table public.quest_cards    enable row level security;

-- A player may read their own role; everyone may read all roles once
-- the game is finished (end-of-game reveal).
create policy "read own role, or all when finished"
  on public.roles for select to authenticated
  using (
    exists (select 1 from public.players p
            where p.id = roles.player_id and p.user_id = auth.uid())
    or exists (select 1 from public.rooms r
               where r.id = roles.room_id and r.status = 'finished')
  );

create policy "read only your own reveal"
  on public.player_reveals for select to authenticated
  using (auth.uid() = user_id);

create policy "game state is public to signed-in players"
  on public.game_state for select to authenticated
  using (true);

create policy "read only your own team vote"
  on public.team_votes for select to authenticated
  using (exists (select 1 from public.players p
                 where p.id = team_votes.player_id and p.user_id = auth.uid()));

create policy "read only your own quest card"
  on public.quest_cards for select to authenticated
  using (exists (select 1 from public.players p
                 where p.id = quest_cards.player_id and p.user_id = auth.uid()));

-- No INSERT/UPDATE/DELETE policies anywhere: mutations happen only
-- through the functions below.

-- The old direct host-update path is no longer needed (start/replay
-- go through functions), so remove it.
drop policy if exists "host can update their room" on public.rooms;

-- ---------- Helpers ----------

create or replace function public._quest_size(p_players int, p_quest int)
returns int language sql immutable as $fn$
  select case p_players
    when 5  then (array[2,3,2,3,3])[p_quest]
    when 6  then (array[2,3,4,3,4])[p_quest]
    when 7  then (array[2,3,3,4,4])[p_quest]
    when 8  then (array[3,4,4,5,5])[p_quest]
    when 9  then (array[3,4,4,5,5])[p_quest]
    when 10 then (array[3,4,4,5,5])[p_quest]
  end;
$fn$;

create or replace function public._evil_count(p_players int)
returns int language sql immutable as $fn$
  select case p_players
    when 5 then 2 when 6 then 2 when 7 then 3
    when 8 then 3 when 9 then 3 when 10 then 4 end;
$fn$;

create or replace function public._fail_threshold(p_players int, p_quest int)
returns int language sql immutable as $fn$
  select case when p_quest = 4 and p_players >= 7 then 2 else 1 end;
$fn$;

-- Caller's player row in a room (or exception).
create or replace function public._me(p_room uuid)
returns public.players language plpgsql stable as $fn$
declare v players;
begin
  select * into v from players where room_id = p_room and user_id = auth.uid();
  if not found then raise exception 'You are not in this room'; end if;
  return v;
end; $fn$;

-- ---------- start_game ----------
-- Host only. Deals roles server-side, computes each player's private
-- reveal, initializes game_state, flips room to in_game.

create or replace function public.start_game(p_room_id uuid, p_options jsonb default '{}'::jsonb)
returns void
language plpgsql security definer set search_path = public as $fn$
declare
  v_room rooms;
  v_me players;
  v_n int;
  v_evil int;
  v_good int;
  v_roles text[] := '{}';
  v_use_percival boolean := coalesce((p_options->>'percival')::boolean, false);
  v_use_morgana  boolean := coalesce((p_options->>'morgana')::boolean, false);
  v_use_mordred  boolean := coalesce((p_options->>'mordred')::boolean, false);
  v_use_oberon   boolean := coalesce((p_options->>'oberon')::boolean, false);
  v_evil_specials int;
  v_good_specials int;
  r record;
  v_i int := 0;
begin
  select * into v_room from rooms where id = p_room_id for update;
  if not found then raise exception 'Room not found'; end if;
  if v_room.status <> 'lobby' then raise exception 'Game already started'; end if;

  v_me := _me(p_room_id);
  if not v_me.is_host then raise exception 'Only the host can start the game'; end if;

  select count(*) into v_n from players where room_id = p_room_id;
  if v_n < 5 or v_n > 10 then raise exception 'Need 5-10 players (have %)', v_n; end if;

  if v_use_percival and not v_use_morgana then
    raise exception 'Percival cannot be in play without Morgana';
  end if;

  v_evil := _evil_count(v_n);
  v_good := v_n - v_evil;

  v_evil_specials := 1 + v_use_morgana::int + v_use_mordred::int + v_use_oberon::int;
  v_good_specials := 1 + v_use_percival::int;
  if v_evil_specials > v_evil then
    raise exception 'Too many evil special roles for % players (% evil seats)', v_n, v_evil;
  end if;
  if v_good_specials > v_good then
    raise exception 'Too many good special roles for % players', v_n;
  end if;

  -- Build the deck
  v_roles := array['merlin'];
  if v_use_percival then v_roles := array_append(v_roles, 'percival'); end if;
  while coalesce(array_length(v_roles,1),0) < v_good loop
    v_roles := array_append(v_roles, 'servant');
  end loop;
  v_roles := array_append(v_roles, 'assassin');
  if v_use_morgana then v_roles := array_append(v_roles, 'morgana'); end if;
  if v_use_mordred then v_roles := array_append(v_roles, 'mordred'); end if;
  if v_use_oberon  then v_roles := array_append(v_roles, 'oberon');  end if;
  while coalesce(array_length(v_roles,1),0) < v_n loop
    v_roles := array_append(v_roles, 'minion');
  end loop;

  -- Compact seat order 0..n-1 (players may have left gaps)
  update players set seat_order = seat_order + 1000 where room_id = p_room_id;
  update players p set seat_order = s.rn - 1
  from (select id, row_number() over (order by seat_order) rn
        from players where room_id = p_room_id) s
  where p.id = s.id;

  -- Shuffle roles onto players
  for r in select id from players where room_id = p_room_id order by random() loop
    v_i := v_i + 1;
    insert into roles (player_id, room_id, role, team)
    values (r.id, p_room_id, v_roles[v_i],
            case when v_roles[v_i] in ('merlin','percival','servant') then 'good' else 'evil' end);
  end loop;

  -- Private reveals
  insert into player_reveals (player_id, room_id, user_id, reveal)
  select p.id, p_room_id, p.user_id,
    case
      -- Evil (except Oberon): see fellow evil, except Oberon
      when ro.team = 'evil' and ro.role <> 'oberon' then
        jsonb_build_object('kind','evil_allies','names',
          coalesce((select jsonb_agg(p2.name order by random())
             from roles r2 join players p2 on p2.id = r2.player_id
             where r2.room_id = p_room_id and r2.team = 'evil'
               and r2.role <> 'oberon' and r2.player_id <> p.id), '[]'::jsonb))
      -- Merlin: sees all evil except Mordred
      when ro.role = 'merlin' then
        jsonb_build_object('kind','merlin_sight','names',
          coalesce((select jsonb_agg(p2.name order by random())
             from roles r2 join players p2 on p2.id = r2.player_id
             where r2.room_id = p_room_id and r2.team = 'evil'
               and r2.role <> 'mordred'), '[]'::jsonb))
      -- Percival: Merlin and Morgana, unordered
      when ro.role = 'percival' then
        jsonb_build_object('kind','percival_sight','names',
          coalesce((select jsonb_agg(p2.name order by random())
             from roles r2 join players p2 on p2.id = r2.player_id
             where r2.room_id = p_room_id and r2.role in ('merlin','morgana')), '[]'::jsonb))
      else jsonb_build_object('kind','nothing')
    end
  from players p join roles ro on ro.player_id = p.id
  where p.room_id = p_room_id;

  insert into game_state (room_id, phase, current_quest, leader_seat, options)
  values (p_room_id, 'propose', 1, floor(random() * v_n)::int, p_options);

  update rooms set status = 'in_game' where id = p_room_id;
end; $fn$;

-- ---------- propose_team ----------

create or replace function public.propose_team(p_room_id uuid, p_player_ids uuid[])
returns void
language plpgsql security definer set search_path = public as $fn$
declare
  v_gs game_state; v_me players; v_n int; v_size int; v_valid int;
begin
  select * into v_gs from game_state where room_id = p_room_id for update;
  if not found or v_gs.phase <> 'propose' then raise exception 'Not in proposal phase'; end if;

  v_me := _me(p_room_id);
  if v_me.seat_order <> v_gs.leader_seat then raise exception 'Only the leader proposes'; end if;

  select count(*) into v_n from players where room_id = p_room_id;
  v_size := _quest_size(v_n, v_gs.current_quest);

  select count(distinct id) into v_valid from players
  where room_id = p_room_id and id = any(p_player_ids);
  if v_valid <> v_size or array_length(p_player_ids, 1) <> v_size then
    raise exception 'Quest % needs exactly % distinct players from this room', v_gs.current_quest, v_size;
  end if;

  update game_state set
    phase = 'team_vote',
    proposal = (select jsonb_agg(jsonb_build_object('player_id', p.id, 'name', p.name)
                                 order by p.seat_order)
                from players p where p.id = any(p_player_ids)),
    votes_in = 0,
    updated_at = now()
  where room_id = p_room_id;
end; $fn$;

-- ---------- cast_team_vote ----------

create or replace function public.cast_team_vote(p_room_id uuid, p_approve boolean)
returns void
language plpgsql security definer set search_path = public as $fn$
declare
  v_gs game_state; v_me players; v_n int; v_votes int; v_approves int; v_next_leader int;
begin
  select * into v_gs from game_state where room_id = p_room_id for update;
  if not found or v_gs.phase <> 'team_vote' then raise exception 'Not in voting phase'; end if;

  v_me := _me(p_room_id);

  insert into team_votes (room_id, quest, attempt, player_id, approve)
  values (p_room_id, v_gs.current_quest, v_gs.vote_track, v_me.id, p_approve)
  on conflict do nothing;
  if not found then raise exception 'You already voted'; end if;

  select count(*) into v_n from players where room_id = p_room_id;
  select count(*), count(*) filter (where approve) into v_votes, v_approves
  from team_votes
  where room_id = p_room_id and quest = v_gs.current_quest and attempt = v_gs.vote_track;

  if v_votes < v_n then
    update game_state set votes_in = v_votes, updated_at = now() where room_id = p_room_id;
    return;
  end if;

  -- Everyone voted: reveal simultaneously
  update game_state set last_vote = (
    select jsonb_build_object(
      'approves', v_approves, 'rejects', v_n - v_approves,
      'attempt', v_gs.vote_track + 1,
      'quest', v_gs.current_quest,
      'votes', (select jsonb_agg(jsonb_build_object('name', p.name, 'approve', tv.approve)
                                 order by p.seat_order)
                from team_votes tv join players p on p.id = tv.player_id
                where tv.room_id = p_room_id and tv.quest = v_gs.current_quest
                  and tv.attempt = v_gs.vote_track))
  ), updated_at = now()
  where room_id = p_room_id;

  if v_approves * 2 > v_n then
    -- Approved: team goes on the quest
    update game_state set phase = 'quest', votes_in = v_n, cards_in = 0, updated_at = now()
    where room_id = p_room_id;
  else
    -- Rejected (majority reject or tie)
    if v_gs.vote_track + 1 >= 5 then
      update game_state set phase = 'finished', winner = 'evil',
        win_reason = 'Five team proposals rejected in a row', vote_track = v_gs.vote_track + 1,
        votes_in = v_n, updated_at = now()
      where room_id = p_room_id;
      update rooms set status = 'finished' where id = p_room_id;
    else
      v_next_leader := (v_gs.leader_seat + 1) % v_n;
      update game_state set phase = 'propose', vote_track = v_gs.vote_track + 1,
        leader_seat = v_next_leader, proposal = null, votes_in = 0, updated_at = now()
      where room_id = p_room_id;
    end if;
  end if;
end; $fn$;

-- ---------- submit_quest_card ----------

create or replace function public.submit_quest_card(p_room_id uuid, p_success boolean)
returns void
language plpgsql security definer set search_path = public as $fn$
declare
  v_gs game_state; v_me players; v_role roles;
  v_n int; v_team_size int; v_cards int; v_fails int; v_threshold int;
  v_result text; v_successes int; v_failures int; v_next_leader int;
begin
  select * into v_gs from game_state where room_id = p_room_id for update;
  if not found or v_gs.phase <> 'quest' then raise exception 'Not in quest phase'; end if;

  v_me := _me(p_room_id);
  if not exists (select 1 from jsonb_array_elements(v_gs.proposal) e
                 where (e->>'player_id')::uuid = v_me.id) then
    raise exception 'You are not on this quest';
  end if;

  select * into v_role from roles where player_id = v_me.id;
  if v_role.team = 'good' and p_success = false then
    raise exception 'Good players must play Success';
  end if;

  insert into quest_cards (room_id, quest, player_id, success)
  values (p_room_id, v_gs.current_quest, v_me.id, p_success)
  on conflict do nothing;
  if not found then raise exception 'You already submitted a card'; end if;

  select count(*) into v_n from players where room_id = p_room_id;
  v_team_size := _quest_size(v_n, v_gs.current_quest);

  select count(*), count(*) filter (where not success) into v_cards, v_fails
  from quest_cards where room_id = p_room_id and quest = v_gs.current_quest;

  if v_cards < v_team_size then
    update game_state set cards_in = v_cards, updated_at = now() where room_id = p_room_id;
    return;
  end if;

  -- All cards in: resolve. Only the FAIL COUNT is ever revealed.
  v_threshold := _fail_threshold(v_n, v_gs.current_quest);
  v_result := case when v_fails >= v_threshold then 'fail' else 'success' end;

  update game_state set
    quest_results = quest_results || jsonb_build_object(
      'quest', v_gs.current_quest, 'result', v_result,
      'fails', v_fails, 'threshold', v_threshold),
    cards_in = v_team_size,
    updated_at = now()
  where room_id = p_room_id
  returning * into v_gs;

  select count(*) filter (where q->>'result' = 'success'),
         count(*) filter (where q->>'result' = 'fail')
  into v_successes, v_failures
  from jsonb_array_elements(v_gs.quest_results) q;

  if v_failures >= 3 then
    update game_state set phase = 'finished', winner = 'evil',
      win_reason = 'Three quests failed', updated_at = now()
    where room_id = p_room_id;
    update rooms set status = 'finished' where id = p_room_id;
  elsif v_successes >= 3 then
    update game_state set phase = 'assassinate', proposal = null, updated_at = now()
    where room_id = p_room_id;
  else
    v_next_leader := (v_gs.leader_seat + 1) % v_n;
    update game_state set phase = 'propose', current_quest = v_gs.current_quest + 1,
      leader_seat = v_next_leader, vote_track = 0, proposal = null,
      votes_in = 0, cards_in = 0, updated_at = now()
    where room_id = p_room_id;
  end if;
end; $fn$;

-- ---------- assassinate ----------

create or replace function public.assassinate(p_room_id uuid, p_target_player_id uuid)
returns void
language plpgsql security definer set search_path = public as $fn$
declare
  v_gs game_state; v_me players; v_my_role roles; v_target roles; v_target_player players;
begin
  select * into v_gs from game_state where room_id = p_room_id for update;
  if not found or v_gs.phase <> 'assassinate' then raise exception 'Not in assassination phase'; end if;

  v_me := _me(p_room_id);
  select * into v_my_role from roles where player_id = v_me.id;
  if v_my_role.role <> 'assassin' then raise exception 'Only the Assassin may do this'; end if;

  select * into v_target from roles where player_id = p_target_player_id and room_id = p_room_id;
  if not found then raise exception 'Target is not in this room'; end if;
  select * into v_target_player from players where id = p_target_player_id;

  update game_state set phase = 'finished',
    winner = case when v_target.role = 'merlin' then 'evil' else 'good' end,
    win_reason = case when v_target.role = 'merlin'
      then format('The Assassin found Merlin (%s)', v_target_player.name)
      else format('The Assassin guessed wrong (%s was not Merlin)', v_target_player.name) end,
    updated_at = now()
  where room_id = p_room_id;
  update rooms set status = 'finished' where id = p_room_id;
end; $fn$;

-- ---------- play_again ----------

create or replace function public.play_again(p_room_id uuid)
returns void
language plpgsql security definer set search_path = public as $fn$
declare v_me players; v_room rooms;
begin
  select * into v_room from rooms where id = p_room_id for update;
  if not found or v_room.status <> 'finished' then raise exception 'Game is not finished'; end if;
  v_me := _me(p_room_id);
  if not v_me.is_host then raise exception 'Only the host can restart'; end if;

  delete from quest_cards    where room_id = p_room_id;
  delete from team_votes     where room_id = p_room_id;
  delete from player_reveals where room_id = p_room_id;
  delete from roles          where room_id = p_room_id;
  delete from game_state     where room_id = p_room_id;
  update rooms set status = 'lobby' where id = p_room_id;
end; $fn$;

-- ---------- Grants ----------

revoke all on function public.start_game(uuid, jsonb)        from public, anon;
revoke all on function public.propose_team(uuid, uuid[])     from public, anon;
revoke all on function public.cast_team_vote(uuid, boolean)  from public, anon;
revoke all on function public.submit_quest_card(uuid, boolean) from public, anon;
revoke all on function public.assassinate(uuid, uuid)        from public, anon;
revoke all on function public.play_again(uuid)               from public, anon;

grant execute on function public.start_game(uuid, jsonb)        to authenticated;
grant execute on function public.propose_team(uuid, uuid[])     to authenticated;
grant execute on function public.cast_team_vote(uuid, boolean)  to authenticated;
grant execute on function public.submit_quest_card(uuid, boolean) to authenticated;
grant execute on function public.assassinate(uuid, uuid)        to authenticated;
grant execute on function public.play_again(uuid)               to authenticated;

-- ---------- Realtime ----------
-- Only public state is broadcast. Secret tables stay out of the publication.
alter publication supabase_realtime add table public.game_state;
