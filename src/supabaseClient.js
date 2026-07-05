import { createClient } from '@supabase/supabase-js'

// Publishable keys are designed to ship in browser bundles — data access
// is enforced by Row Level Security, not by hiding this key. Env vars
// override the fallbacks if you ever point at a different project.
const url =
  import.meta.env.VITE_SUPABASE_URL || 'https://jlztqbzntounkidsutpr.supabase.co'
const key =
  import.meta.env.VITE_SUPABASE_ANON_KEY ||
  'sb_publishable_0XCs-k8YN7_5P1KDmzNOzQ_IK1K9djg'

// Sessions persist in localStorage by default, so a refresh keeps the
// same anonymous user id — that id is the player's identity.
export const supabase = createClient(url, key)

// Returns the current user id, signing in anonymously on first visit.
export async function ensureSignedIn() {
  const { data: sessionData } = await supabase.auth.getSession()
  if (sessionData.session?.user) return sessionData.session.user.id

  const { data, error } = await supabase.auth.signInAnonymously()
  if (error) throw error
  return data.user.id
}
