import { useEffect, useMemo, useRef, useState } from 'react'
import { supabase } from './supabaseClient'

const QUEST_SIZES = {
  5: [2, 3, 2, 3, 3], 6: [2, 3, 4, 3, 4], 7: [2, 3, 3, 4, 4],
  8: [3, 4, 4, 5, 5], 9: [3, 4, 4, 5, 5], 10: [3, 4, 4, 5, 5],
}

const ROLE_INFO = {
  merlin:   { label: 'Merlin',   blurb: 'You see the forces of evil — but if the Assassin unmasks you, all is lost. Be subtle.' },
  percival: { label: 'Percival', blurb: 'You see Merlin… and Morgana. One is true. Protect the right one.' },
  servant:  { label: 'Loyal Servant of Arthur', blurb: 'You know nothing. Trust wisely.' },
  assassin: { label: 'Assassin', blurb: 'If good wins three quests, you get one shot at naming Merlin.' },
  morgana:  { label: 'Morgana',  blurb: 'You appear as Merlin to Percival. Deceive him.' },
  mordred:  { label: 'Mordred',  blurb: 'Merlin cannot see you. Use the shadows.' },
  oberon:   { label: 'Oberon',   blurb: 'Evil, but alone — you do not know your allies, and they do not know you.' },
  minion:   { label: 'Minion of Mordred', blurb: 'Sow doubt. Fail quests. Protect the identity of your team.' },
}

export default function Game({ room, players, me, userId }) {
  const [gs, setGs] = useState(null)
  const [myRole, setMyRole] = useState(null)
  const [myReveal, setMyReveal] = useState(null)
  const [allRoles, setAllRoles] = useState(null)
  const [error, setError] = useState('')
  const [busy, setBusy] = useState(false)
  const [selected, setSelected] = useState([])
  const [votedFor, setVotedFor] = useState(null)   // `${quest}-${attempt}`
  const [cardFor, setCardFor] = useState(null)     // `${quest}`
  const [roleHidden, setRoleHidden] = useState(false)
  const gsRef = useRef(null)

  const n = players.length
  const leader = gs ? players.find((p) => p.seat_order === gs.leader_seat) : null
  const iAmLeader = leader && leader.user_id === userId
  const questSize = gs ? QUEST_SIZES[n]?.[gs.current_quest - 1] : 0
  const onTeam = gs?.proposal?.some((t) => t.player_id === me.id)
  const voteKey = gs ? `${gs.current_quest}-${gs.vote_track}` : ''
  const results = gs?.quest_results || []

  useEffect(() => {
    let active = true

    async function fetchState() {
      const { data } = await supabase
        .from('game_state').select('*').eq('room_id', room.id).maybeSingle()
      if (active && data) { setGs(data); gsRef.current = data }
    }
    async function fetchSecrets() {
      const { data: role } = await supabase
        .from('roles').select('*').eq('player_id', me.id).maybeSingle()
      const { data: reveal } = await supabase
        .from('player_reveals').select('*').eq('player_id', me.id).maybeSingle()
      if (active) { setMyRole(role); setMyReveal(reveal?.reveal || null) }
    }

    fetchState()
    fetchSecrets()

    const channel = supabase
      .channel(`game:${room.id}`)
      .on('postgres_changes',
        { event: '*', schema: 'public', table: 'game_state', filter: `room_id=eq.${room.id}` },
        (payload) => {
          if (!active) return
          if (payload.eventType === 'DELETE') return
          setGs(payload.new); gsRef.current = payload.new
        })
      .subscribe()

    return () => { active = false; supabase.removeChannel(channel) }
  }, [room.id, me.id])

  // End of game: fetch the full role reveal
  useEffect(() => {
    if (gs?.phase !== 'finished') return
    let active = true
    supabase.from('roles').select('*').eq('room_id', room.id).then(({ data }) => {
      if (active && data) setAllRoles(data)
    })
    return () => { active = false }
  }, [gs?.phase, room.id])

  async function call(fn, args) {
    setError(''); setBusy(true)
    const { error } = await supabase.rpc(fn, args)
    setBusy(false)
    if (error) { setError(error.message); return false }
    return true
  }

  function toggleSelect(pid) {
    setSelected((cur) =>
      cur.includes(pid) ? cur.filter((x) => x !== pid)
      : cur.length < questSize ? [...cur, pid] : cur
    )
  }

  async function submitProposal() {
    if (await call('propose_team', { p_room_id: room.id, p_player_ids: selected })) setSelected([])
  }
  async function vote(approve) {
    if (await call('cast_team_vote', { p_room_id: room.id, p_approve: approve })) setVotedFor(voteKey)
  }
  async function playCard(success) {
    if (await call('submit_quest_card', { p_room_id: room.id, p_success: success })) setCardFor(String(gs.current_quest))
  }
  async function assassinate(pid) {
    if (!window.confirm('Name this player as Merlin? This ends the game.')) return
    await call('assassinate', { p_room_id: room.id, p_target_player_id: pid })
  }

  if (!gs || !myRole) {
    return <div className="shell centered"><p className="muted">Dealing fate…</p></div>
  }

  const revealText = (() => {
    if (!myReveal) return null
    const names = (myReveal.names || []).join(', ')
    switch (myReveal.kind) {
      case 'evil_allies': return names ? `Your fellow evil: ${names}` : 'You have no known allies.'
      case 'merlin_sight': return `You sense evil in: ${names}`
      case 'percival_sight': return `One of ${names} is Merlin. The other is Morgana.`
      default: return 'You know nothing beyond your own heart.'
    }
  })()

  return (
    <div className="shell game">
      {/* Scoreboard */}
      <header className="scoreboard">
        <div className="quests">
          {[1, 2, 3, 4, 5].map((q) => {
            const r = results.find((x) => x.quest === q)
            const cls = r ? (r.result === 'success' ? 'q ok' : 'q bad')
              : q === gs.current_quest && gs.phase !== 'finished' ? 'q now' : 'q'
            return (
              <div key={q} className={cls}>
                <span className="q-size">{QUEST_SIZES[n]?.[q - 1]}</span>
                {q === 4 && n >= 7 && <span className="q-note">2✗</span>}
              </div>
            )
          })}
        </div>
        <div className="track">
          <span className="track-label">Rejections</span>
          {[0, 1, 2, 3, 4].map((i) => (
            <span key={i} className={`dot ${i < gs.vote_track ? 'bad-dot' : ''}`} />
          ))}
        </div>
      </header>

      {/* Secret role card */}
      <section className={`card role-card ${myRole.team}`}>
        <button className="role-toggle" onClick={() => setRoleHidden(!roleHidden)}>
          {roleHidden ? 'Show my role' : 'Hide'}
        </button>
        {!roleHidden && (
          <>
            <p className="eyebrow">{myRole.team === 'good' ? 'Loyal to Arthur' : 'Minion of Mordred'}</p>
            <h2 className="role-name">{ROLE_INFO[myRole.role].label}</h2>
            <p className="muted small">{ROLE_INFO[myRole.role].blurb}</p>
            {revealText && <p className="reveal">{revealText}</p>}
          </>
        )}
      </section>

      {/* Last vote result */}
      {gs.last_vote && gs.phase !== 'finished' && (
        <details className="card slim">
          <summary>
            Last vote — {gs.last_vote.approves} approve / {gs.last_vote.rejects} reject
          </summary>
          <p className="muted small vote-detail">
            {gs.last_vote.votes.map((v) => `${v.name} ${v.approve ? '✓' : '✗'}`).join('  ·  ')}
          </p>
        </details>
      )}

      {/* Phase panel */}
      <section className="card">
        {gs.phase === 'propose' && (
          <>
            <h2 className="phase-title">Quest {gs.current_quest} — choose a team of {questSize}</h2>
            {iAmLeader ? (
              <>
                <ul className="pick-list">
                  {players.map((p) => (
                    <li key={p.id}>
                      <button
                        className={`pick ${selected.includes(p.id) ? 'picked' : ''}`}
                        onClick={() => toggleSelect(p.id)}
                      >
                        {p.name}{p.id === me.id ? ' (you)' : ''}
                      </button>
                    </li>
                  ))}
                </ul>
                <button className="btn primary" disabled={selected.length !== questSize || busy}
                  onClick={submitProposal}>
                  Propose team ({selected.length}/{questSize})
                </button>
              </>
            ) : (
              <p className="muted">Waiting for <strong>{leader?.name}</strong> to propose a team…</p>
            )}
          </>
        )}

        {gs.phase === 'team_vote' && (
          <>
            <h2 className="phase-title">Vote on {leader?.name}'s team</h2>
            <p className="proposal">{gs.proposal?.map((t) => t.name).join(' · ')}</p>
            {votedFor === voteKey ? (
              <p className="muted">Vote locked. {gs.votes_in} of {n} in…</p>
            ) : (
              <div className="btn-row">
                <button className="btn approve" disabled={busy} onClick={() => vote(true)}>Approve</button>
                <button className="btn reject" disabled={busy} onClick={() => vote(false)}>Reject</button>
              </div>
            )}
            <p className="muted small">{gs.votes_in} of {n} votes in — revealed together. A tie fails.
              {gs.vote_track === 4 && <strong> Fifth rejection loses the game for Good.</strong>}
            </p>
          </>
        )}

        {gs.phase === 'quest' && (
          <>
            <h2 className="phase-title">Quest {gs.current_quest} is underway</h2>
            <p className="proposal">{gs.proposal?.map((t) => t.name).join(' · ')}</p>
            {onTeam ? (
              cardFor === String(gs.current_quest) ? (
                <p className="muted">Card played. {gs.cards_in} of {questSize} in…</p>
              ) : (
                <div className="btn-row">
                  <button className="btn approve" disabled={busy} onClick={() => playCard(true)}>Success</button>
                  {myRole.team === 'evil' && (
                    <button className="btn reject" disabled={busy} onClick={() => playCard(false)}>Fail</button>
                  )}
                </div>
              )
            ) : (
              <p className="muted">You are not on this quest. {gs.cards_in} of {questSize} cards in…</p>
            )}
            {gs.current_quest === 4 && n >= 7 && (
              <p className="muted small">This quest needs TWO fails to fail.</p>
            )}
          </>
        )}

        {gs.phase === 'assassinate' && (
          <>
            <h2 className="phase-title">Three quests won… but evil has one last blade</h2>
            {myRole.role === 'assassin' ? (
              <>
                <p className="muted small">Confer with your allies, then name Merlin:</p>
                <ul className="pick-list">
                  {players.filter((p) => p.id !== me.id).map((p) => (
                    <li key={p.id}>
                      <button className="pick" disabled={busy} onClick={() => assassinate(p.id)}>{p.name}</button>
                    </li>
                  ))}
                </ul>
              </>
            ) : (
              <p className="muted">The Assassin is choosing their target…</p>
            )}
          </>
        )}

        {gs.phase === 'finished' && (
          <>
            <h2 className={`winner ${gs.winner}`}>
              {gs.winner === 'good' ? 'GOOD TRIUMPHS' : 'EVIL REIGNS'}
            </h2>
            <p className="muted">{gs.win_reason}</p>
            {allRoles && (
              <ul className="roster">
                {players.map((p) => {
                  const r = allRoles.find((x) => x.player_id === p.id)
                  return (
                    <li key={p.id} className="roster-row">
                      <span className={`dot ${r?.team === 'evil' ? 'bad-dot' : 'ok-dot'}`} />
                      <span className="pname">{p.name}</span>
                      <span className={`badge ${r?.team}`}>{r ? ROLE_INFO[r.role].label : '…'}</span>
                    </li>
                  )
                })}
              </ul>
            )}
            {me.is_host && (
              <button className="btn primary" disabled={busy}
                onClick={() => call('play_again', { p_room_id: room.id })}>
                Play again
              </button>
            )}
          </>
        )}
      </section>

      {error && <p className="error">{error}</p>}
    </div>
  )
}
