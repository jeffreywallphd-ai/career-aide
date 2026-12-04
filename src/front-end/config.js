// FairLine backend settings.
// Paste your Supabase project's URL and "anon public" key here
// (Supabase dashboard → Project Settings → API).
// The anon key is meant to be public: every rule is enforced in the database.
// Leave both empty to run the original offline demo.
window.FAIRLINE_CONFIG = {
  supabaseUrl: '',
  supabaseAnonKey: '',
  // Students must sign in with this domain (also enforced by the database).
  studentDomain: 'mtu.edu'
};
