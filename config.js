// Supabase settings for sign-in and saved history.
// Leave these empty to run in guest mode (history stays in the browser).
// The anon key is a public, browser-safe key: row level security in schema.sql
// is what keeps each person's data private. Never put the service_role key here.
window.CHEAPEST_PLATE_CONFIG = {
  supabaseUrl: "",        // e.g. "https://abcdefgh.supabase.co"
  supabaseAnonKey: "",    // Project Settings → API → anon public key
  google: false           // set to true after enabling the Google provider in Supabase
};
