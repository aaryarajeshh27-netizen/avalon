# Avalon Online — Complete Game

Full real-time multiplayer *The Resistance: Avalon* for 5–10 phones: lobby by room code, server-side secret role dealing (Merlin, Percival, Morgana, Mordred, Oberon), team proposals, simultaneous voting with the 5-rejection vote track, secret quest cards (fail counts only ever revealed), the two-fail rule on Quest 4 at 7+ players, assassination endgame, full role reveal, and play-again.

**Security model:** all game logic runs in SECURITY DEFINER Postgres functions; roles/reveals/votes/cards are protected by per-player RLS and are never sent to clients who shouldn't see them. Verified by a 42-assertion simulation suite (`supabase/migrations` apply cleanly to Postgres 16) plus a live end-to-end game.

**Stack:** React (Vite) + Supabase (Postgres, Realtime, Anonymous Auth, RLS). Deploys to Vercel.

---

## ✅ Backend already set up (done July 2026)

The Supabase side is **fully configured and smoke-tested** — you don't need to redo it:

- Project **avalon** created (`jlztqbzntounkidsutpr`, us-east-1)
- Migrations `0001_phase1_lobby.sql` AND `0002_game.sql` both executed on the live project (tables, RLS, all game functions, realtime)
- Anonymous sign-ins **enabled** and verified end-to-end
- Backend smoke test passed: room created + joined via RPC by two anonymous users; direct table INSERT correctly rejected (403). A leftover test room exists in the DB — delete via Table Editor if you like.
- Project URL and publishable key are baked into `src/supabaseClient.js` as fallbacks (publishable keys are safe in client code; RLS enforces access), and `.env` is included for local dev. **No Vercel env vars needed.**

## Run locally

```bash
npm install
npm run dev
```

To test multiplayer locally, open a second browser or incognito window (it gets its own anonymous user) and join with the room code. To test on phones: `npm run dev -- --host`, then open `http://<your-computer's-LAN-IP>:5173` on the same Wi-Fi — or just deploy.

## Deploy to Vercel

1. Push this folder to a GitHub repo.
2. In Vercel: **Add New Project** → import the repo. Vite is auto-detected (build `npm run build`, output `dist`).
3. Deploy — no environment variables required. Share the URL with players.

---

## Phase 1 verification checklist (do this before Phase 2)

- [ ] Open the app on **two devices**. Each should silently get its own anonymous identity.
- [ ] Device A: enter a name → **Create Game** → a 5-character code shows big on screen (no O/0/I/1 characters).
- [ ] Device B: **Join Game** → enter the code → both devices now show **both players in the list, live**, with green online dots.
- [ ] Refresh device B mid-lobby → it rejoins the same room as the same player (no duplicate entry).
- [ ] Start button appears **only on the host's screen** and stays disabled until 5 players are in.
- [ ] With 5+ players, host taps **Start Game** → every device flips to the "quest begins" placeholder in real time.
- [ ] Try joining a nonsense code → clean error, no crash.

## How the pieces fit (for Phase 2 context)

- **Identity:** `supabase.auth.signInAnonymously()` on first load; the session persists in localStorage, so the anonymous `user_id` survives refreshes. This id is what RLS will use to protect secret roles in Phase 2.
- **Room create/join** run as `SECURITY DEFINER` Postgres functions (`create_room`, `join_room`) — code generation and seat assignment are server-side and race-free (the room row is locked during joins). Clients cannot INSERT into `rooms`/`players` directly.
- **Realtime:** one channel per room. `postgres_changes` subscriptions (filtered by `room_id`) drive the durable state — player list and room status — while **presence** drives the live online/offline dots. Rejoin-after-refresh re-reads state from the DB, so the database stays authoritative.
- **RLS today:** lobby data (names, seats) is readable by any signed-in user; nothing secret exists yet. Phase 2 adds a `player_reveals` table where `SELECT` is restricted to `auth.uid() = user_id` — that's where the actual secrets live.

## Project layout

```
supabase/migrations/0001_phase1_lobby.sql   # all SQL: tables, RLS, functions, realtime
src/supabaseClient.js                        # client + anonymous sign-in
src/App.jsx                                  # landing, create/join, rejoin-on-refresh
src/Lobby.jsx                                # realtime roster, presence, host start
src/index.css                                # mobile-first styles
```
