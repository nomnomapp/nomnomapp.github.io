// Privacy and moderation tests: loads schema.sql and every migration (002 to 008) into an in-memory Postgres (PGlite),
// then checks the thresholds, what the public functions return, what the anon role can reach, and review reports.
// Run: npm test
import { PGlite } from "@electric-sql/pglite";
import fs from "fs";
import { fileURLToPath } from "url"; import path from "path";
const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const read = (f) => fs.readFileSync(path.join(repo, f), "utf8");
const db = new PGlite();
let fail = 0;
const ok = (name, cond, got) => { console.log((cond ? "PASS " : "FAIL ") + name + (cond ? "" : "\n     got: " + JSON.stringify(got))); if (!cond) fail++; };

// A stand-in for Supabase: roles, an auth.uid() that reads a setting, and the default table grants Supabase gives anon and authenticated.
await db.exec(`create schema auth; create table auth.users (id uuid primary key, created_at timestamptz not null default now() - interval '30 days');
  create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
  create role anon; create role authenticated;
  grant usage on schema public, auth to anon, authenticated;
  grant execute on function auth.uid() to anon, authenticated;
  alter default privileges in schema public grant all on tables to anon, authenticated;
  alter default privileges in schema public grant execute on functions to anon, authenticated;`);
for (const f of ["schema.sql", "migrations/002_find_a_deal.sql", "migrations/003_spending.sql", "migrations/004_privacy_hardening.sql", "migrations/005_review_moderation.sql", "migrations/006_review_fixes.sql", "migrations/007_recency_midnight_fix.sql", "migrations/008_discover_member_prices.sql"]) await db.exec(read(f));
for (const f of ["migrations/004_privacy_hardening.sql", "migrations/005_review_moderation.sql", "migrations/006_review_fixes.sql", "migrations/007_recency_midnight_fix.sql", "migrations/008_discover_member_prices.sql"]) await db.exec(read(f));   // safe to run twice
const U = (n) => `00000000-0000-0000-0000-${String(n).padStart(12, "0")}`;
for (let i = 1; i <= 14; i++) await db.query("insert into auth.users values ($1)", [U(i)]);
const q = async (sql, args) => (await db.query(sql, args)).rows;
const as = async (role, uid, fn) => {            // run fn as an API role; always go back to the owner
  await db.exec(`set role ${role}; select set_config('test.uid', '${uid || ""}', false)`);
  try { return await fn(); } finally { await db.exec("reset role; select set_config('test.uid', '', false)"); }
};
const fails = async (fn) => { try { await fn(); return null; } catch (e) { return e.message; } };

// ---- thresholds: web and database agree
const js = read("thresholds.js");
const jsNum = (k) => +js.match(new RegExp(k + "\\s*:\\s*(\\d+)"))[1];
const sqlNum = async (fn) => +(await q(`select public.${fn}() as v`))[0].v;
const settings = (await q("select public.nomnom_settings() as s"))[0].s;
const jsSettings = Object.fromEntries([...js.matchAll(/^\s*(\w+):\s*(\d+)/gm)].map(m => [m[1], +m[2]]));
ok("thresholds.js matches nomnom_settings() key for key", JSON.stringify(Object.keys(jsSettings).sort().map(k => [k, jsSettings[k]])) === JSON.stringify(Object.keys(settings).sort().map(k => [k, settings[k]])), [jsSettings, settings]);
ok("thresholds.js minPeople matches privacy_min_people()", jsNum("minPeople") === await sqlNum("privacy_min_people") && jsNum("minPeople") === 3, [jsNum("minPeople"), await sqlNum("privacy_min_people")]);
ok("thresholds.js rangePeople matches privacy_range_min_people()", jsNum("rangePeople") === await sqlNum("privacy_range_min_people") && jsNum("rangePeople") === 5, jsNum("rangePeople"));
ok("thresholds.js reportsToHide matches review_report_threshold()", jsNum("reportsToHide") === await sqlNum("review_report_threshold") && jsNum("reportsToHide") === 3, jsNum("reportsToHide"));
// the figures written into the static pages are the same numbers
const pages = ["index.html", "privacy.html", "terms.html"].map(read).join("\n");
const bad = [...pages.matchAll(/data-pv="(\w+)"[^>]*>([^<]*)</g)].filter(m => String(jsNum(m[1])) !== m[2].trim());
ok("static page figures match thresholds.js", bad.length === 0 && /data-pv="minPeople"/.test(pages), bad.map(m => m[0]));

// ---- name matching
const nn = async (s) => (await q("select public.norm_name($1) as v", [s]))[0].v;
ok("norm_name: case, spaces, trailing punctuation", await nn("  Chicken   BIRYANI!! ") === "chicken biryani", await nn("  Chicken   BIRYANI!! "));
ok("norm_name: tabs, newlines and non-breaking spaces collapse", await nn("Chicken \t Biryani\n") === "chicken biryani", await nn("Chicken \t Biryani\n"));
ok("norm_name: Unicode forms (ligature, full-width)", await nn("ﬁsh curry") === "fish curry" && await nn("Ｆish curry.") === "fish curry", [await nn("ﬁsh curry"), await nn("Ｆish curry.")]);
ok("norm_name: other scripts are kept", await nn("বিরিয়ানি ") === "বিরিয়ানি", await nn("বিরিয়ানি "));
ok("norm_name: different items stay different", await nn("Half plate") !== await nn("Full plate") && await nn("Boneless") !== await nn("Bone-in"), 0);
ok("norm_name: spelling still matters", await nn("Biriyani") !== await nn("Biryani"), 0);

// ---- data
let seq = 0;
async function add(u, rest, totals, o = {}) {
  await db.query(`insert into comparisons (user_id, city, area_key, dish, variant, qty, restaurant, winner, total, saved, totals, members, coupon_applied, ordered_from, price, rating, created_at)
    values ($1,$2,$3,$4,$5,$6,$7,'x',1,0,$8::jsonb,$9,$10,$11,$12,$13,now() - ($14 || ' hours')::interval)`,
    [U(u), o.city ?? "Bengaluru", o.area ?? "560012", o.dish ?? "Chicken Biryani", o.variant === undefined ? "Full plate" : o.variant, o.qty ?? 1, rest,
     JSON.stringify(totals), o.members === undefined ? [] : o.members, !!o.coupon, o.ordered ?? null, o.price ?? null, o.rating ?? null, String(o.hours ?? 1 + seq++ / 100)]);
}
const find = async (a = {}) => (await q(`select find_deals($1,$2,$3,$4,$5,$6,$7::text[],$8,$9,$10,$11) as r`,
  [a.city ?? "Bengaluru", a.dish ?? "chicken biryani", a.variant ?? "full plate", a.area ?? null, a.qty ?? 1, a.days === undefined ? 30 : a.days, a.members ?? [],
   a.minUsers ?? 3, a.strongUsers ?? 5, 5, 7]))[0].r;
const names = (r) => r.restaurants.map(x => x.name);

// Restaurant A: 3 people. B: 2 people only. C: 5 people. D: 3 people but every entry used a coupon.
for (const [u, p] of [[1, 299], [2, 301], [3, 300]]) await add(u, "Restaurant A", { Swiggy: p, Zomato: p + 15 });
for (const [u, p] of [[1, 199], [2, 201]]) await add(u, "Restaurant B", { Swiggy: p });
for (const [u, p] of [[1, 250], [2, 252], [3, 254], [4, 256], [5, 258]]) await add(u, "Restaurant C", { Swiggy: p, magicpin: p - 20 });
for (const u of [1, 2, 3]) await add(u, "Restaurant D", { Swiggy: 99 }, { coupon: true });
let r = await find();
ok("3 people are enough, 2 are not (city)", names(r).includes("Restaurant A") && !names(r).includes("Restaurant B"), names(r));
ok("coupon entries never appear", !names(r).includes("Restaurant D"), names(r));
ok("the browser cannot lower the floor (p_min_users = 1)", !names(await find({ minUsers: 1, strongUsers: 1 })).includes("Restaurant B"), names(await find({ minUsers: 1 })));
ok("the browser cannot lower the floor (p_min_users = 0 or null)", !names(await find({ minUsers: 0 })).includes("Restaurant B") && !names(await find({ minUsers: null })).includes("Restaurant B"), 0);
const A = r.restaurants.find(x => x.name === "Restaurant A"), C = r.restaurants.find(x => x.name === "Restaurant C");
ok("median across people, one price each", +A.best.median === 300 && A.best.app === "Swiggy" && A.best.contributors === 3, A.best);
ok("min/max hidden below 5 people", A.best.low === null && A.best.high === null && A.apps.every(a => a.low === null && a.high === null), A.best);
ok("min/max shown at 5 people (rounded to ₹5)", +C.apps.find(a => a.app === "Swiggy").low === 250 && +C.apps.find(a => a.app === "Swiggy").high === 260, C.apps);
ok("recency is a coarse label, no timestamp", ["today", "this week", "this month", "earlier"].includes(A.best.recency) && !("last" in A.best) && !/\d{4}-\d{2}-\d{2}T/.test(JSON.stringify(r)), A.best);
ok("ranked by cheapest app: C's magicpin ₹234 → ₹235 first", names(r)[0] === "Restaurant C" && +r.restaurants[0].best.median === 235, r.restaurants.map(x => [x.name, x.best.median]));
ok("no 'insufficient' tier any more", r.restaurants.every(x => x.best.confidence === "strong" || x.best.confidence === "limited"), r.restaurants.map(x => x.best.confidence));
ok("totals count only what is shown", r.contributors === 5 && r.observations === 3 + 3 + 5 + 5 && r.thresholds.min_users === 3 && r.thresholds.range_users === 5, [r.contributors, r.observations, r.thresholds]);

// recency labels
const lab = async (h) => (await q("select public.recency_label(now() - ($1 || ' hours')::interval) as v", [String(h)]))[0].v;
const lbl = [await lab(0), await lab(24 * 3), await lab(24 * 20), await lab(24 * 60)];
ok("recency labels", lbl[0] === "today" && lbl[1] === "this week" && lbl[2] === "this month" && lbl[3] === "earlier", lbl);
const src = (await q("select pg_get_functiondef('public.recency_label(timestamptz)'::regprocedure) as d"))[0].d;
ok("'today' rounds the hour in India time (not UTC), so it's right just after midnight IST", /date_trunc\('hour', now\(\) at time zone 'Asia\/Kolkata'\)/.test(src), src);

// Matching: case, spaces and trailing punctuation do not matter; different menu items never merge
for (const [u, v, p] of [[1, "Half plate", 110], [2, "  HALF   plate. ", 112], [3, "half plate!", 111]]) await add(u, "Restaurant E", { Swiggy: p }, { variant: v });
r = await find({ variant: "Half Plate" });
ok("normalised variants merge into one half-plate result", names(r).join() === "Restaurant E" && +r.restaurants[0].best.median === 110, r.restaurants.map(x => [x.name, x.best.median]));
r = await find({ variant: "Full plate" });
ok("half plate never in full-plate results", !names(r).includes("Restaurant E"), names(r));
ok("other menu items are offered only with enough people", r.other_variants.length === 1 && r.other_variants[0].variant === "Half Plate" && r.other_variants[0].observations === 3, r.other_variants);
await add(4, "Restaurant F", { Swiggy: 70 }, { variant: "Quarter plate" }); await add(5, "Restaurant F", { Swiggy: 72 }, { variant: "Quarter plate" });
ok("a menu item with 2 people is not even named", !(await find()).other_variants.some(v => /quarter/i.test(v.variant)), (await find()).other_variants);
await add(1, "restaurant  a.", { Swiggy: 301 }); await add(2, "RESTAURANT A", { Swiggy: 302 });   // same restaurant, different spelling
r = await find();
ok("restaurant spelling variants are one restaurant", names(r).filter(n => /^restaurant a/i.test(n)).length === 1 && r.restaurants.find(x => /^restaurant a/i.test(x.name)).best.observations === 5, r.restaurants.map(x => [x.name, x.best.observations]));

// Areas: same floor
for (const u of [1, 2]) await add(u, "Restaurant G", { Swiggy: 150 }, { area: "560102" });
for (const u of [1, 2, 3]) await add(u, "Restaurant H", { Swiggy: 160 }, { area: "560102" });
r = await find({ area: "560102" });
ok("area search: 3 people shown, 2 hidden", names(r).join() === "Restaurant H", names(r));

// Members stay apart; unknown membership is counted only when enough people
for (const [u, p] of [[1, 150], [2, 152], [3, 151]]) await add(u, "Restaurant M", { Swiggy: p }, { members: ["Swiggy One"], dish: "Veg Roll", variant: "" });
for (const [u, p] of [[1, 350], [2, 352], [3, 351]]) await add(u, "Restaurant M", { Swiggy: p }, { members: [], dish: "Veg Roll", variant: "" });
for (const u of [4, 5]) await add(u, "Restaurant M", { Swiggy: 99 }, { members: null, dish: "Veg Roll", variant: "" });
ok("non-member search ₹351 → ₹350", +(await find({ dish: "veg roll", variant: "" })).restaurants[0].best.median === 350, 0);
r = await find({ dish: "veg roll", variant: "", members: ["swiggy"] });
ok("member search ₹151 → ₹150; 2 unknown-membership rows are not counted out loud", +r.restaurants[0].best.median === 150 && r.unknown_membership === 0, [r.restaurants[0].best, r.unknown_membership]);
await add(6, "Restaurant M", { Swiggy: 98 }, { members: null, dish: "Veg Roll", variant: "" });
ok("3 people with unknown membership are reported", (await find({ dish: "veg roll", variant: "", members: ["swiggy"] })).unknown_membership === 3, 0);

// Quantity is never merged
for (const u of [1, 2, 3]) await add(u, "Restaurant A", { Swiggy: 580 }, { qty: 2 });
ok("2-portion orders separate", +(await find({ qty: 2 })).restaurants[0].best.median === 580 && +(await find()).restaurants.find(x => x.name === "Restaurant A").best.median === 300, 0);

// ---- Discover
const pop = async (city = "Bengaluru", days = 30, area = null) => (await q("select popular_stats($1,$2,$3) as r", [city, days, area]))[0].r;
for (const u of [1, 2]) await add(u, "Restaurant P", { Swiggy: 200 }, { dish: "Dal Makhani", variant: "", ordered: "Swiggy", price: 210, rating: 5 });
let s = await pop();
ok("popular: dish with 2 people hidden, totals hidden below 3 people", !s.dishes.some(d => /dal makhani/i.test(d.name)), s.dishes.map(d => [d.name, d.people]));
await add(3, "Restaurant P", { Swiggy: 200 }, { dish: "Dal Makhani", variant: "", ordered: "Swiggy", price: 230 });
s = await pop();
const dm = s.dishes.find(d => /dal makhani/i.test(d.name));
ok("popular: 3 people shown with a median price", dm && dm.people === 3 && dm.typical_price === 210, dm);
ok("popular: ratings hidden until 5 different raters", dm.rating === null && dm.ratings === null, dm);
await add(4, "Restaurant P", { Swiggy: 200 }, { dish: "Dal Makhani", variant: "", ordered: "Swiggy", price: 220, rating: 4 }); await add(3, "Restaurant P", { Swiggy: 200 }, { dish: "Dal Makhani", variant: "", ordered: "Swiggy", price: 220, rating: 3 });
s = await pop(); const dm2 = s.dishes.find(d => /dal makhani/i.test(d.name));
ok("popular: 4 raters is still not enough", dm2.ratings === null && dm2.rating === null, dm2);
await add(5, "Restaurant P", { Swiggy: 200 }, { dish: "Dal Makhani", variant: "", ordered: "Swiggy", price: 220, rating: 4 });
s = await pop(); const dm3 = s.dishes.find(d => /dal makhani/i.test(d.name));
ok("popular: 5 raters → one rating per person, rounded to the half star", dm3.ratings === 5 && +dm3.rating === 4, dm3);   // per person 5,5,3,4,4 → 4.2 → 4.0
ok("popular: typical price is per person, rounded to ₹5", dm3.typical_price === 220, dm3);   // per person 210,210,225,220,220 → 220
for (const u of [1, 2, 3]) await add(u, "Restaurant Q", { Swiggy: 120 }, { dish: "Coupon Special", variant: "", ordered: "Swiggy", price: 120, coupon: true });
ok("popular: coupon entries are not counted", !(await pop()).dishes.some(d => /coupon special/i.test(d.name)), 0);
ok("popular: all time (days = 0) works", (await pop("Bengaluru", 0)).dishes.length >= 1, 0);
ok("popular: nothing in an empty city, counts hidden", (await pop("Nowhere")).total === null && (await pop("Nowhere")).dishes.length === 0, await pop("Nowhere"));
const val = (await q("select value_stats('Bengaluru', null, 30) as v"))[0].v;
ok("value: no timestamps, no coupon restaurant, only well-evidenced restaurants", !/\d{4}-\d{2}-\d{2}T/.test(JSON.stringify(val)) && !JSON.stringify(val).includes("Restaurant D") && val.cheapest_for_popular.every(x => x.restaurant_contributors >= 3), val.cheapest_for_popular);
ok("value: a restaurant with 2 people never appears", !JSON.stringify(val).includes("Restaurant B") && !JSON.stringify(val).includes("Restaurant G"), 0);
const noPeople = (await q("select value_stats('Nowhere', null, 30) as v"))[0].v;
const vNon = (await q("select value_stats('Bengaluru', null, 30) as v"))[0].v.cheapest_for_popular.find(x => /veg roll/i.test(x.dish));
const vMem = (await q("select value_stats('Bengaluru', null, 30, 3, '{Swiggy}') as v"))[0].v.cheapest_for_popular.find(x => /veg roll/i.test(x.dish));
ok("value: non-member prices by default (Veg Roll ₹350)", vNon && +vNon.median === 350, vNon);
ok("value: with a Swiggy One membership, Swiggy uses member prices only (₹150)", vMem && +vMem.median === 150 && vMem.app === "Swiggy", vMem);
const overloads = (await q("select count(*)::int as n from pg_proc where proname = 'value_stats'"))[0].n;
ok("value_stats has exactly one version (no ambiguous overloads)", overloads === 1, overloads);
ok("value: empty place → no counts", noPeople.observations === null && noPeople.comparisons === null, noPeople);

// ---- suggestions
await add(7, "Spicy Hut", { Swiggy: 100 }, { dish: "Kathi Roll", variant: "Egg" });
await add(8, "Spicy hut ", { Swiggy: 100 }, { dish: "Kathi Roll", variant: "Chicken" });
await add(9, "Call me on 9876543210", { Swiggy: 100 }, { dish: "Kathi Roll", variant: "Egg" });
await add(9, "fuck pizza", { Swiggy: 100 }, { dish: "Kathi Roll", variant: "" });
const sug = async (k, dish = null, city = "Bengaluru") => (await q("select name_suggestions($1,$2,$3) as r", [city, k, dish]))[0].r;
const rs = await sug("restaurant");
ok("suggestions: restaurant spellings, one per name, most used first", rs.includes("Spicy Hut") && rs.filter(x => /spicy hut/i.test(x)).length === 1 && rs[0] === "Restaurant A" || rs.includes("Restaurant A"), rs);
ok("suggestions: phone numbers and abuse are never suggested", !rs.some(x => /98765/.test(x)) && !rs.some(x => /fuck/i.test(x)), rs);
const vs = await sug("variant", "kathi roll!");
ok("suggestions: menu items for that dish only", vs.includes("Egg") && vs.includes("Chicken") && !vs.includes("Full plate"), vs);
ok("suggestions: a city with no reports gets none; bad kinds get none", (await sug("dish", null, "Nowhere")).length === 0 && (await sug("city")).length === 0, 0);
ok("suggestions: dish list", (await sug("dish")).includes("Kathi Roll"), await sug("dish"));

// ---- what the API roles can reach
const e1 = await as("anon", null, () => fails(() => db.query("select count(*) from comparisons")));
ok("anon cannot read comparisons (orders, reviews)", /permission denied/.test(e1 || ""), e1);
const e2 = await as("anon", null, () => fails(() => db.query("select * from profiles")));
ok("anon cannot read profiles", /permission denied/.test(e2 || ""), e2);
for (const t of ["review_reports", "blocked_terms"]) {
  const e = await as("authenticated", U(1), () => fails(() => db.query(`select * from ${t}`)));
  ok(`signed-in users cannot read ${t}`, /permission denied/.test(e || ""), e);
}
const mine = await as("authenticated", U(1), async () => (await q("select count(*)::int as n, count(*) filter (where user_id <> $1)::int as others from comparisons", [U(1)]))[0]);
ok("signed-in user sees only their own comparisons", mine.n > 0 && mine.others === 0, mine);
const theirs = await as("authenticated", U(14), async () => (await q("select count(*)::int as n from comparisons"))[0].n);
ok("a user with no history sees none of anyone else's", theirs === 0, theirs);
const before = (await q("select count(*)::int as n from comparisons"))[0].n;
await as("authenticated", U(14), () => db.query("delete from comparisons"));
ok("…and can't delete anyone else's rows", before > 30 && (await q("select count(*)::int as n from comparisons"))[0].n === before, before);
const fn = async (sig, role) => (await q(`select has_function_privilege('${role}', '${sig}', 'execute') as v`))[0].v;
ok("anon can call the public aggregate functions", await fn("public.popular_stats(text,integer,text)", "anon") && await fn("public.find_deals(text,text,text,text,integer,integer,text[],integer,integer,integer,integer)", "anon") && await fn("public.value_stats(text,text,integer,integer,text[])", "anon") && await fn("public.recent_reviews(text,text,integer)", "anon") && await fn("public.name_suggestions(text,text,text)", "anon"), 0);
ok("anon and signed-in users cannot call internal or operator functions",
  !(await fn("public.deal_observations(text,text,integer)", "anon")) && !(await fn("public.moderate_review(text)", "anon")) && !(await fn("public.moderate_review(text)", "authenticated"))
  && !(await fn("public.restore_review(uuid)", "authenticated")) && !(await fn("public.restore_review(uuid)", "anon")) && !(await fn("public.pending_reviews()", "authenticated")), 0);
ok("only signed-in users can report", !(await fn("public.report_review(uuid)", "anon")) && await fn("public.report_review(uuid)", "authenticated"), 0);
const sEmpty = await as("anon", null, async () => (await q("select popular_stats('Bengaluru', 30, null) as r"))[0].r);
ok("anon gets aggregates through the function", Array.isArray(sEmpty.dishes), sEmpty);

// ---- review reports
await db.query(`insert into comparisons (user_id, city, area_key, dish, restaurant, winner, total, saved, totals, ordered_from, price, review) values ($1,'Bengaluru','560012','Roll','Rev Place','x',1,0,'{}','Swiggy',100,'Bland and cold, would not order again.')`, [U(10)]);
const rid = (await q("select id from comparisons where user_id = $1 and review is not null", [U(10)]))[0].id;
const status = async () => (await q("select review_status as s from comparisons where id = $1", [rid]))[0].s;
const visible = async () => (await q("select recent_reviews('Bengaluru', null, 30) as r"))[0].r.some(x => x.id === rid);
const report = (u) => as("authenticated", U(u), async () => (await q("select report_review($1) as r", [rid]))[0].r);
ok("review starts public", await status() === "ok" && await visible(), await status());
ok("authors can't report their own review", await report(10) === "own" && await status() === "ok", 0);
ok("first report counts", await report(1) === "reported", 0);
ok("same account twice counts once", await report(1) === "already", 0);
ok("second report: still public", await report(2) === "reported" && await status() === "ok" && await visible(), await status());
ok("third distinct report hides it as pending_review", await report(3) === "hidden" && await status() === "pending_review" && !(await visible()), await status());
ok("recent_reviews gives a coarse recency, not a date", (await q("select recent_reviews('Bengaluru', null, 30) as r"))[0].r.every(x => ["today", "this week", "this month", "earlier"].includes(x.recency) && !("at" in x)), 0);
ok("reporting an already hidden review changes nothing", await report(4) === "hidden", 0);
ok("anon cannot report", /permission denied/.test(await as("anon", null, () => fails(() => db.query("select report_review($1)", [rid]))) || ""), 0);
const unhide = await as("authenticated", U(10), () => fails(() => db.query("update comparisons set review_status = 'ok' where id = $1", [rid])));
ok("author can't un-hide through the API (column is not writable)", /permission denied/.test(unhide || "") && await status() === "pending_review", [unhide, await status()]);
await as("authenticated", U(10), () => db.query("update comparisons set review = 'Bland and cold, honestly.' where id = $1", [rid]));
ok("editing the text doesn't lift the hide", await status() === "pending_review" && !(await visible()), await status());
ok("pending_reviews() lists it for the operator", (await q("select * from pending_reviews()")).some(x => x.id === rid && x.reports === 3), await q("select * from pending_reviews()"));
ok("restore_review puts it back", (await q("select restore_review($1) as r", [rid]))[0].r === "ok" && await status() === "ok" && await visible(), await status());
ok("earlier reports no longer count; the same people can't re-report", await report(1) === "already" && await report(2) === "already" && await status() === "ok", await status());
ok("it takes 3 new accounts to hide it again", await report(5) === "reported" && await report(6) === "reported" && await report(7) === "hidden" && await status() === "pending_review", await status());
// legacy status keeps working
await db.exec("select set_config('nomnom.review_status_change', 'on', false)");
await db.query("update comparisons set review_status = 'reported', review_restored_at = null where id = $1", [rid]);
await db.exec("select set_config('nomnom.review_status_change', 'off', false)");
ok("legacy 'reported' rows stay hidden and can be restored", !(await visible()) && (await q("select restore_review($1) as r", [rid]))[0].r === "ok" && await visible(), 0);
ok("a review with abuse stays hidden even if restored", (await (async () => {
  await db.query("update comparisons set review = 'what an idiot', review_status = 'pending_review' where id = $1", [rid]);   // owner bypasses the trigger? it re-moderates
  return (await q("select restore_review($1) as r", [rid]))[0].r;
})()) === "hidden", 0);

// ---- 006: the exploits from the critical review
const city = "Pune";
const ins = (u, cols) => as("authenticated", U(u), () => db.query(
  `insert into comparisons (${Object.keys(cols).join(",")}) values (${Object.keys(cols).map((_, i) => "$" + (i + 1)).join(",")}) returning id`,
  Object.values(cols).map(v => v !== null && typeof v === "object" ? JSON.stringify(v) : v)));
const row = (extra = {}) => ({ city, dish: "Kathi Roll", restaurant: "Roll Corner", winner: "Swiggy", total: 100, saved: 0, totals: { Swiggy: 100, Zomato: 110 }, ...extra });
const status2 = async (id) => (await q("select review_status as s, reviewed_at, review_restored_at from comparisons where id = $1", [id]))[0];
// A/B. moderation columns can't be written
const myRev = (await ins(11, row({ review: "Soggy and late, would not order again." }))).rows[0].id;
for (const col of ["review_restored_at = '2999-01-01'", "reviewed_at = '2999-01-01'", "review_status = 'ok'", "created_at = now()", "user_id = '" + U(12) + "'", "totals = '{}'", "names_public = true"]) {
  const e = await as("authenticated", U(11), () => fails(() => db.query(`update comparisons set ${col} where id = $1`, [myRev])));
  ok(`author can't write ${col.split(" ")[0]}`, /permission denied/.test(e || ""), e);
}
const e3 = await fails(() => ins(11, row({ review: "x y z", review_restored_at: "2999-01-01" })));
ok("…nor set review_restored_at on insert", /permission denied/.test(e3 || ""), e3);
// C. the 20-a-day review limit holds
let posted = 0, limitErr = null;
for (let i = 0; i < 21; i++) { try { await ins(12, row({ review: "Review number " + i + " was fine." })); posted++; } catch (e) { limitErr = e.message; } }
ok("20 reviews a day, then a clear error", posted === 20 && /20 reviews a day/.test(limitErr || ""), [posted, limitErr]);
// D. clear-and-repost keeps a hide
const reportAs = (u, id) => as("authenticated", U(u), async () => (await q("select report_review($1) as r", [id]))[0].r);
for (const u of [1, 2, 3]) await reportAs(u, myRev);
ok("3 reports hide it", (await status2(myRev)).s === "pending_review", await status2(myRev));
await as("authenticated", U(11), () => db.query("update comparisons set review = null where id = $1", [myRev]));
await as("authenticated", U(11), () => db.query("update comparisons set review = 'Soggy and late, would not order again.' where id = $1", [myRev]));
ok("clearing and re-posting the same text keeps it hidden", (await status2(myRev)).s === "pending_review", await status2(myRev));
// E. reporters: new accounts and a daily limit
await db.query("insert into auth.users (id, created_at) values ($1, now())", [U(20)]);
const fresh = (await ins(13, row({ review: "Crisp and hot, good value." }))).rows[0].id;
ok("accounts younger than a day can't report", await reportAs(20, fresh) === "new", 0);
const targets = [];
for (let i = 0; i < 11; i++) targets.push((await ins(14, row({ review: "Plain review " + i + " about the rolls." }))).rows[0].id);
const results = []; for (const id of targets) results.push(await reportAs(4, id));
ok("one account can report 10 reviews a day, then 'limit'", results.slice(0, 10).every(x => x === "reported") && results[10] === "limit", results);
// F. names that fail the filter never reach public figures
for (const t of ["Call 98765 43210", "+91 98765-43210 for deals", "Join t.me/cheapfood", "bit.ly/xyz deals", "wa.me/919876543210"])
  ok(`filter catches "${t}"`, (await q("select moderate_review($1) as v", [t]))[0].v === "hidden", 0);
ok("filter still lets normal names and reviews through", (await q("select moderate_review('Chicken 65 (boneless)') a, moderate_review('Paradise Biryani') b, moderate_review('Hot, on time. 2 plates for 450, worth it.') c"))[0].c === "ok" && (await q("select moderate_review('Chicken 65 (boneless)') a"))[0].a === "ok", 0);
ok("…and the old .com check now works", (await q("select moderate_review('order from cheapfood.com') v"))[0].v === "hidden", 0);
for (const u of [1, 2, 3]) await add(u, "Call 98765 43210", { "WhatsApp 98765 43210 50% off": 90, Swiggy: 120 }, { city, dish: "Spam Roll", variant: "", ordered: "Swiggy", price: 120 });
for (const u of [1, 2, 3]) await db.query("update comparisons set winner = 'WhatsApp 98765 43210 50% off' where user_id = $1 and dish = 'Spam Roll'", [U(u)]);
const pune = JSON.stringify(await pop(city)) + JSON.stringify(await find({ city, dish: "spam roll", variant: "" })) + JSON.stringify((await q("select value_stats($1, null, 30) as v", [city]))[0].v);
ok("filtered names appear nowhere in public output", !/98765|WhatsApp|Spam Roll/i.test(pune), pune.slice(0, 300));
// G. row checks
const tooMany = Object.fromEntries(Array.from({ length: 13 }, (_, i) => ["App" + i, 100]));
for (const [label, extra] of [["13 apps", { totals: tooMany }], ["a 41-character app name", { totals: { ["x".repeat(41)]: 100 } }], ["a negative price", { price: -2000000000 }], ["a price above ₹1,00,000", { totals: { Swiggy: 100001 } }], ["a text price", { totals: { Swiggy: "100" } }]]) {
  const e = await fails(() => ins(15, row(extra)));
  ok(`rejects ${label}`, /check constraint/.test(e || ""), e);
}
// H. logged orders are not dish prices
for (const u of [5, 6, 7]) await ins(u, row({ dish: "Biryani", restaurant: "Paradise", totals: { Swiggy: 850 }, winner: "Swiggy", ordered_from: "Swiggy", price: 850, source: "log" }));
ok("'Log an order' totals don't count in Find a deal", (await find({ city, dish: "biryani", variant: "" })).restaurants.length === 0, 0);
// I. one account can't swing app stats or "cheapest most often"
for (const u of [1, 2, 3]) await add(u, "Wrap House", { Swiggy: 100, Zomato: 120 }, { city: "Kochi", dish: "Wrap", variant: "" });
await db.query("update comparisons set winner = 'Swiggy' where city = 'Kochi'");
await db.query(`insert into comparisons (user_id, city, dish, restaurant, winner, total, saved, totals, members)
  select $1, 'Kochi', 'Wrap', 'Wrap House', 'Zomato', 100, 0, '{"Swiggy": 400, "Zomato": 100}', '{}' from generate_series(1, 150)`, [U(4)]);
const kv = (await q("select value_stats('Kochi', null, 30) as v"))[0].v;
const sw = kv.aggregators.find(a => a.app === "Swiggy"), zo = kv.aggregators.find(a => a.app === "Zomato");
ok("150 rows from one account count as one person", sw.cheapest_pct === 75 && zo.cheapest_pct === 25 && sw.people === 4, kv.aggregators);
const kw = await pop("Kochi");
ok("winners count people, not rows", kw.winners[0].name === "Swiggy" && kw.winners[0].people === 3 && !kw.winners.some(w => w.name === "Zomato"), kw.winners);
await db.query("insert into comparisons (user_id, city, dish, restaurant, winner, total, saved, totals) select u, 'Kochi', 'Solo', 'Solo Place', 'Ownly', 1, 0, '{\"Ownly\": 1}' from unnest($1::uuid[]) u", [[U(5), U(6), U(7)]]);
ok("single-app records never count as a win", !(await pop("Kochi")).winners.some(w => w.name === "Ownly"), (await pop("Kochi")).winners);
// J/K. fixed periods and server-side grading
ok("odd periods snap to the fixed ones (20 days → 30)", JSON.stringify(await pop("Bengaluru", 20)) === JSON.stringify(await pop("Bengaluru", 30)) && JSON.stringify(await pop("Bengaluru", 2)) === JSON.stringify(await pop("Bengaluru", 7)), 0);
const g1 = await q("select find_deals('Bengaluru','chicken biryani','full plate',null,1,30,'{}',1,1,1,1) as r"), g2 = await q("select find_deals('Bengaluru','chicken biryani','full plate',null,1,30,'{}',99,99,99,99) as r");
ok("find_deals ignores the grading numbers the browser sends", JSON.stringify(g1[0].r) === JSON.stringify(g2[0].r), 0);
// L. long arguments are cheap
let t0 = Date.now(); await q("select find_deals('Bengaluru', $1, '', null, 1, 30, '{}') as r", ["biryani ".repeat(25000)]);
ok("a 200 KB dish name returns quickly", Date.now() - t0 < 3000, Date.now() - t0);
// M/N. honest numbers
const bv = (await q("select value_stats('Bengaluru', null, 30) as v"))[0].v.best_value;
ok("best-value contributors are real people counts", bv.every(x => x.contributors <= 14), bv);
for (const u of [1, 2, 3]) await add(u, "Pizza Place", { Swiggy: 100 }, { city: "Goa", dish: "Pizza", variant: "", ordered: "Swiggy", price: 100 });
for (const u of [4, 5, 6, 7]) await add(u, "Pizza Place", { Swiggy: 400 }, { city: "Goa", dish: "Pizza", variant: "", qty: 4, ordered: "Swiggy", price: 400 });
const goa = (await pop("Goa")).dishes;
ok("typical price is per quantity", goa.find(d => d.name === "Pizza").typical_price === 100 && goa.find(d => d.name === "4 × Pizza").typical_price === 400, goa);
// O. reviews by area need 3 reviewers
await ins(8, row({ city: "Agra", area_key: "282001", review: "Only review in this PIN, decent rolls." }));
ok("a lone reviewer's PIN shows no reviews", (await q("select recent_reviews('Agra', '282001', 10) as r"))[0].r.length === 0 && (await q("select recent_reviews('Agra', null, 10) as r"))[0].r.length === 1, 0);
// P. contributions from accounts younger than a day don't count yet
for (const n of [21, 22, 23]) { await db.query("insert into auth.users (id, created_at) values ($1, now())", [U(n)]); await add(n, "New Kid", { Swiggy: 150 }, { city: "Surat", dish: "Khaman", variant: "", ordered: "Swiggy", price: 150 }); }
ok("brand-new accounts aren't counted yet", (await find({ city: "Surat", dish: "khaman", variant: "" })).restaurants.length === 0 && (await pop("Surat")).dishes.length === 0, 0);
// Q. grants
ok("anon can't call report_review; signed-in users can't TRUNCATE",
  !(await fn("public.report_review(uuid)", "anon")) && !(await q("select has_table_privilege('authenticated', 'public.comparisons', 'truncate') as v"))[0].v, 0);
ok("helper functions that read reports or the filter are closed", !(await fn("public.review_report_count(uuid,timestamptz)", "anon")) && !(await fn("public.public_name_ok(text)", "authenticated")), 0);
// R. saves per day
await db.query("insert into auth.users (id) values ($1)", [U(24)]);
await db.query(`insert into comparisons (user_id, city, dish, restaurant, winner, total, saved, totals)
  select $1, 'Nagpur', 'Poha', 'Stall', 'Swiggy', 50, 0, '{"Swiggy": 50}' from generate_series(1, 200)`, [U(24)]);
const e201 = await fails(() => db.query(`insert into comparisons (user_id, city, dish, restaurant, winner, total, saved, totals) values ($1, 'Nagpur', 'Poha', 'Stall', 'Swiggy', 50, 0, '{"Swiggy": 50}')`, [U(24)]));
ok("200 saves a day per account, then a clear error", /up to 200 entries a day/.test(e201 || ""), e201);

console.log(fail ? `${fail} FAILED` : "ALL PASS");
process.exit(fail ? 1 : 0);
