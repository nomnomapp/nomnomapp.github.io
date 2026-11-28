// Supabase settings for sign-in and saved history.
// Leave these empty to run in guest mode (history stays in the browser).
// The anon key is a public, browser-safe key: row level security in schema.sql
// is what keeps each person's data private. Never put the service_role key here.
window.CHEAPEST_PLATE_CONFIG = {
  supabaseUrl: "https://pdmvyujstqqqygwhsstr.supabase.co",
  supabaseAnonKey: "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InBkbXZ5dWpzdHFxcXlnd2hzc3RyIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTU4NTM5NDYsImV4cCI6MjExMTQyOTk0Nn0.9s_evJZ5i8n3vOYqGfkyqP4bjSpheW5CW3T37Y01j7g",
  google: true            // the Google provider is switched on in Supabase; set to false to hide the button
};
