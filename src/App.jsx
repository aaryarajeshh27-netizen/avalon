import { useEffect, useState } from 'react'
import { supabase, ensureSignedIn } from './supabaseClient'
import Lobby from './Lobby'

const STORAGE_NAME = 'avalon_name'
const STORAGE_ROOM = 'avalon_room_code'

export default function App() {
  const [userId, setUserId] = useState(null)
  const [booting, setBooting] = useState(true)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState('')

  const [name, setName] = useState(() => localStorage.getItem(STORAGE_NAME) || '')
  const [joinCode, setJoinCode] = useState('')
  const [mode, setMode] = useState('landing') // landing | join
  const [room, setRoom] = useState(null)
  const [me, setMe] = useState(null)

  // Sign in anonymously (or restore session), then try to rejoin a
  // saved room so a refresh drops the player back into their lobby.
  useEffect(() => {
    let cancelled = false
    ;(async () => {
      try {
        const uid = await ensureSignedIn()
        if (cancelled) return
        setUserId(uid)

        const savedCode = localStorage.getItem(STORAGE_ROOM)
        if (savedCode) {
          const { data, error } = await supabase.rpc('join_room', {
            p_code: savedCode,
            p_name: localStorage.getItem(STORAGE_NAME) || '',
          })
          if (!cancelled && !error && data) {
            setRoom(data.room)
            setMe(data.player)
          } else if (!cancelled) {
            localStorage.removeItem(STORAGE_ROOM)
          }
        }
      } catch (e) {
        if (!cancelled) setError(e.message || 'Could not connect')
      } finally {
        if (!cancelled) setBooting(false)
      }
    })()
    return () => {
      cancelled = true
    }
  }, [])

  function enterRoom(data) {
    localStorage.setItem(STORAGE_NAME, name.trim())
    localStorage.setItem(STORAGE_ROOM, data.room.code)
    setRoom(data.room)
    setMe(data.player)
  }

  async function handleCreate() {
    setError('')
    if (!name.trim()) return setError('Enter your name first')
    setBusy(true)
    const { data, error } = await supabase.rpc('create_room', {
      p_name: name.trim(),
    })
    setBusy(false)
    if (error) return setError(error.message)
    enterRoom(data)
  }

  async function handleJoin() {
    setError('')
    if (!name.trim()) return setError('Enter your name first')
    if (!joinCode.trim()) return setError('Enter a room code')
    setBusy(true)
    const { data, error } = await supabase.rpc('join_room', {
      p_code: joinCode.trim().toUpperCase(),
      p_name: name.trim(),
    })
    setBusy(false)
    if (error) return setError(error.message)
    enterRoom(data)
  }

  function handleLeave() {
    localStorage.removeItem(STORAGE_ROOM)
    setRoom(null)
    setMe(null)
    setMode('landing')
    setJoinCode('')
  }

  if (booting) {
    return (
      <div className="shell centered">
        <p className="muted">Entering the realm…</p>
      </div>
    )
  }

  if (room && me) {
    return <Lobby userId={userId} initialRoom={room} me={me} onLeave={handleLeave} />
  }

  return (
    <div className="shell centered">
      <header className="brand">
        <h1>Avalon</h1>
        <p className="tagline">good &amp; evil at the round table</p>
      </header>

      <div className="card">
        <label className="field">
          <span>Your name</span>
          <input
            value={name}
            onChange={(e) => setName(e.target.value)}
            maxLength={24}
            placeholder="e.g. Aarya"
            autoComplete="off"
          />
        </label>

        {mode === 'landing' && (
          <div className="stack">
            <button className="btn primary" onClick={handleCreate} disabled={busy}>
              {busy ? 'Creating…' : 'Create Game'}
            </button>
            <button className="btn" onClick={() => setMode('join')} disabled={busy}>
              Join Game
            </button>
          </div>
        )}

        {mode === 'join' && (
          <div className="stack">
            <label className="field">
              <span>Room code</span>
              <input
                className="code-input"
                value={joinCode}
                onChange={(e) => setJoinCode(e.target.value.toUpperCase())}
                maxLength={6}
                placeholder="ABCDE"
                autoCapitalize="characters"
                autoComplete="off"
              />
            </label>
            <button className="btn primary" onClick={handleJoin} disabled={busy}>
              {busy ? 'Joining…' : 'Join'}
            </button>
            <button className="btn ghost" onClick={() => setMode('landing')} disabled={busy}>
              Back
            </button>
          </div>
        )}

        {error && <p className="error">{error}</p>}
      </div>
    </div>
  )
}
