// Privacy and moderation numbers: the single place they live on the web side.
// index.html, privacy.html and terms.html word every explanation from these.
// The database enforces the same numbers on its own (nomnom_settings() in migrations/006 lists them), so changing a
// number here only changes the wording, never what is shown. tests/privacy.test.mjs fails if the two drift apart.
window.NOMNOM_PRIVACY = Object.freeze({
  minPeople: 3,          // every public figure (city or area) needs at least this many different people
  rangePeople: 5,        // lowest and highest single report are shown only with at least this many people
  ratingPeople: 5,       // an average rating is shown only when this many different people rated
  priceStep: 5,          // public prices are rounded to the nearest ₹5
  reportsToHide: 3,      // different signed-in people who must report a review before it is hidden
  reportsPerDay: 10,     // reports one account can make in a day
  accountAgeHours: 24,   // contributions and reports from younger accounts don't count yet
  strongPeople: 5,       // "Strong evidence" in Find a deal
  strongReports: 5,
  freshDays: 7,
  savesPerDay: 200       // saves one account can make in a day
});
