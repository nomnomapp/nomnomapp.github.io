// Privacy thresholds: the single place the numbers live on the web side.
// index.html uses them to word every on-page explanation; privacy.html fills its figures from them.
// The database enforces the same numbers on its own, in privacy_min_people(), privacy_range_min_people()
// and review_report_threshold() (migrations/004 and 005). tests/privacy.test.mjs fails if the two drift apart.
// Raising a number here without changing the database only changes the wording, never what is shown.
window.NOMNOM_PRIVACY = Object.freeze({
  minPeople: 3,        // every public figure (city or area) needs at least this many different people
  rangePeople: 5,      // lowest and highest single report are shown only with at least this many people
  reportsToHide: 3,    // different signed-in people who must report a review before it is hidden
  strongPeople: 5,     // "Strong evidence" in Find a deal (grading only; cannot lower minPeople)
  strongReports: 5,
  freshDays: 7
});
