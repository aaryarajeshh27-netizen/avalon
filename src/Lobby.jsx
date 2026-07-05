import { useEffect, useRef, useState } from 'react'
import { supabase } from './supabaseClient'
import Game from './Game'

export default function Lobby({ userId, initialRoom, me, onLeave }) {
  const [room, setRoom] = useState(initialRoom)
  const [players, setPlayers] = useState([])
  const [online, setOnline] = useState(new Set())
  const [error, setError] = useState('')
  const [opts, setOpts] = useState({ percival: false, morgana: false, mordred: false, oberon: false })
  const channelRef = useRef(null)

  const isHost = me.user_id === userId && me.is_host
  const count = players.length
  const canStart = count >= 5 && count <= 10

  useEffect(() => {
    let active = true

    async function fetchPlayers() {
      const { data, error } = await supabase
        .from('players')
        .select('*')
        .eq('room_id', initialRoom.id)
        .order('seat_order', { ascending: true })
      if (active && !error) setPlayers(data)
    }

    fetchPlayers()

    // One channel per room: DB change events for the durable state
    // (players list, room status) + presence for live online/offline.
    const channel = supabase.channel(`room:${initialRoom.id}`, {
      config: { presence: { key: userId } },
    })

    channel
      .on(
        'postgres_changes',
        {
          event: '*',
          schema: 'public',
          table: 'players',
          filter: `room_id=eq.${initialRoom.id}`,
        },
        fetchPlayers
      )
      .on(
        'postgres_changes',
        {
          event: 'UPDATE',
          schema: 'public',
          table: 'rooms',
          filter: `id=eq.${initialRoom.id}`,
        },
        (payload) => {
          if (active) setRoom(payload.new)
        }
      )
      .on('presence', { event: 'sync' }, () => {
        if (active) setOnline(new Set(Object.keys(channel.presenceState())))
      })
      .subscribe(async (status) => {
        if (status === 'SUBSCRIBED') {
          await channel.track({ online_at: new Date().toISOString() })
        }
      })

    channelRef.current = channel

    return () => {
      active = false
      supabase.removeChannel(channel)
    }
  }, [initialRoom.id, userId])

  async function handleStart() {
    setError('')
    const { error } = await supabase.rpc('start_game', {
      p_room_id: room.id,
      p_options: opts,
    })
    if (error) setError(error.message)
    // Everyone (including the host) picks up the change via realtime.
  }

  function toggleOpt(key) {
    setOpts((cur) => {
      const next = { ...cur, [key]: !cur[key] }
      if (key === 'morgana' && !next.morgana) next.percival = false // Percival requires Morgana
      return next
    })
  }

  async function handleLeave() {
    await supabase.from('players').delete().eq('id', me.id)
    onLeave()
  }

  if (room.status === 'in_game' || room.status === 'finished') {
    return <Game room={room} players={players} me={me} userId={userId} />
  }

  return (
    <div className="shell">
      <header className="lobby-head">
        <p className="eyebrow">Room code</p>
        <div className="room-code">{room.code}</div>
        <p className="muted">Others join at this site with the code above</p>
      </header>

      <section className="card">
        <div className="roster-head">
          <h2>Knights assembled</h2>
          <span className={`count ${canStart ? 'ok' : ''}`}>{count}/10</span>
        </div>

        <ul className="roster">
          {players.map((p) => (
            <li key={p.id} className="roster-row">
              <span className={`dot ${online.has(p.user_id) ? 'on' : ''}`} />
              <span className="pname">
                {p.name}
                {p.user_id === userId && <em> (you)</em>}
              </span>
              {p.is_host && <span className="badge">Host</span>}
            </li>
          ))}
        </ul>

        {count < 5 && (
          <p className="muted small">Need at least 5 players to start.</p>
        )}

        {isHost && (
          <div className="options">
            <p className="eyebrow">Optional roles</p>
            {[
              ['morgana', 'Morgana — appears as Merlin to Percival'],
              ['percival', 'Percival — sees Merlin & Morgana (needs Morgana)'],
              ['mordred', 'Mordred — hidden from Merlin'],
              ['oberon', 'Oberon — evil, but unknown to all'],
            ].map(([key, label]) => (
              <label key={key} className={`opt ${key === 'percival' && !opts.morgana ? 'disabled' : ''}`}>
                <input
                  type="checkbox"
                  checked={opts[key]}
                  disabled={key === 'percival' && !opts.morgana}
                  onChange={() => toggleOpt(key)}
                />
                <span>{label}</span>
              </label>
            ))}
          </div>
        )}

        {isHost ? (
          <button
            className="btn primary"
            onClick={handleStart}
            disabled={!canStart}
          >
            {canStart ? 'Start Game' : `Start Game (${count}/5 minimum)`}
          </button>
        ) : (
          <p className="muted small">
            Waiting for the host to start the game…
          </p>
        )}

        <button className="btn ghost" onClick={handleLeave}>
          Leave room
        </button>

        {error && <p className="error">{error}</p>}
      </section>
    </div>
  )
}
