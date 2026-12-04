// Stand-in for @supabase/supabase-js used only by the local end-to-end test.
// The "signed-in user" is whatever uuid is in localStorage.fake_uid.
export function createClient() {
  const listeners = [];
  const uid = () => localStorage.getItem('fake_uid') || null;
  const session = () => (uid() ? { user: { id: uid() }, access_token: 'fake' } : null);
  return {
    auth: {
      getSession: async () => ({ data: { session: session() } }),
      onAuthStateChange: (cb) => { listeners.push(cb); return { data: { subscription: { unsubscribe() {} } } }; },
      signInWithOtp: async ({ email }) => { window.__lastOtp = email; return { error: null }; },
      signOut: async () => { localStorage.removeItem('fake_uid'); listeners.forEach((cb) => cb('SIGNED_OUT', null)); return { error: null }; },
    },
    rpc: async (fn, args) => {
      window.__rpcLog = (window.__rpcLog || []).concat([fn]);
      const r = await fetch('/rpc', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ fn, args, uid: uid() }) });
      return r.json();
    },
    channel: () => { const ch = { on: () => ch, subscribe: () => ch }; return ch; },
  };
}
