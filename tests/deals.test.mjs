// Ranking-engine baseline (migration 002 behaviour; the privacy floor and later changes are tested in privacy.test.mjs): loads schema.sql and migrations/002_find_a_deal.sql into an in-memory Postgres (PGlite)
// and checks the ten cases from the Find a Deal brief, plus quantity, Discover value stats and privacy. Run: npm test
import { PGlite } from "@electric-sql/pglite";
import fs from "fs";
import { fileURLToPath } from "url"; import path from "path";
const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const db = new PGlite();
await db.exec(`create schema auth; create table auth.users (id uuid primary key);
  create function auth.uid() returns uuid language sql stable as 'select null::uuid';
  create role anon; create role authenticated;`);
await db.exec(fs.readFileSync(repo + "/schema.sql", "utf8"));
await db.exec(fs.readFileSync(repo + "/migrations/002_find_a_deal.sql", "utf8"));
// run the migration twice: it must be safe to re-run
await db.exec(fs.readFileSync(repo + "/migrations/002_find_a_deal.sql", "utf8"));
const U = (n) => `00000000-0000-0000-0000-${String(n).padStart(12, "0")}`;
for (let i = 1; i <= 12; i++) await db.query("insert into auth.users values ($1)", [U(i)]);
let fail = 0;
const ok = (name, cond, got) => { console.log((cond ? "PASS " : "FAIL ") + name + (cond ? "" : "\n     got: " + JSON.stringify(got))); if (!cond) fail++; };
async function add(u, rest, totals, o = {}) {
  await db.query(`insert into comparisons (user_id, city, area_key, dish, variant, qty, restaurant, winner, total, saved, totals, members, created_at)
    values ($1,$2,$3,$4,$5,$6,$7,'x',1,0,$8::jsonb,$9,now() - ($10 || ' hours')::interval)`,
    [U(u), o.city ?? "Bengaluru", o.area ?? "560012", o.dish ?? "Chicken Biryani", o.variant ?? "Full plate", o.qty ?? 1, rest,
     JSON.stringify(totals), o.members === undefined ? [] : o.members, String(o.hours ?? 1)]);
}
const find = async (args = {}) => (await db.query(
  `select find_deals($1,$2,$3,$4,$5,$6,$7::text[]) as r`,
  [args.city ?? "Bengaluru", args.dish ?? "chicken biryani", args.variant ?? "full plate", args.area === undefined ? null : args.area, args.qty ?? 1,
   args.days === undefined ? 30 : args.days, args.members ?? []])).rows[0].r;
const best = (r) => r.restaurants[0] && { name: r.restaurants[0].name, app: r.restaurants[0].best.app, median: +r.restaurants[0].best.median, conf: r.restaurants[0].best.confidence };

// 1. One restaurant, three apps (two contributors so it is "limited", not insufficient)
await add(1, "Restaurant A", { Swiggy: 299, Zomato: 315, magicpin: 249 });
await add(2, "Restaurant A", { Swiggy: 301, Zomato: 317, magicpin: 251 });
let r = await find();
ok("1 one restaurant, three apps → magicpin ₹250", JSON.stringify(best(r)) === JSON.stringify({ name: "Restaurant A", app: "magicpin", median: 250, conf: "limited" }), best(r));
ok("1 other app prices listed in price order", r.restaurants[0].apps.map(a => a.app).join(",") === "magicpin,Swiggy,Zomato", r.restaurants[0].apps.map(a => a.app));

// 2. Several restaurants, same dish
await add(3, "Restaurant B", { Swiggy: 279, Zomato: 295 }); await add(4, "Restaurant B", { Swiggy: 281, Zomato: 297 });
await add(5, "Restaurant C", { Swiggy: 320, Zomato: 315, magicpin: 289 }); await add(6, "Restaurant C", { Swiggy: 320, Zomato: 315, magicpin: 291 });
r = await find();
ok("2 ranks A (₹250 magicpin) < B (₹280 Swiggy) < C (₹290 magicpin)",
   r.restaurants.map(x => `${x.name}:${x.best.app}:${+x.best.median}`).join(" | ") === "Restaurant A:magicpin:250 | Restaurant B:Swiggy:280 | Restaurant C:magicpin:290", r.restaurants.map(x => `${x.name}:${x.best.app}:${x.best.median}`));

// 3. Variants are never merged
await add(7, "Restaurant D", { Swiggy: 99 }, { variant: "Half plate" }); await add(8, "Restaurant D", { Swiggy: 101 }, { variant: "  HALF   plate " });
r = await find();
ok("3 half plate not mixed into full plate", !r.restaurants.some(x => x.name === "Restaurant D"), r.restaurants.map(x => x.name));
ok("3 other variant offered separately", r.other_variants.some(v => /half plate/i.test(v.variant) && v.observations === 2), r.other_variants);
r = await find({ variant: "half plate" });
ok("3 half plate search (case/space-insensitive) finds D ₹100", best(r)?.name === "Restaurant D" && best(r).median === 100, best(r));

// 4. Localities
await add(9, "Restaurant E", { Swiggy: 199 }, { area: "560102" }); await add(10, "Restaurant E", { Swiggy: 201 }, { area: "560102" });
r = await find({ area: "560012" });
ok("4 area 560012 excludes 560102's Restaurant E", !r.restaurants.some(x => x.name === "Restaurant E") && best(r).name === "Restaurant A", r.restaurants.map(x => x.name));
r = await find({ area: "560102" });
ok("4 area 560102 finds Restaurant E ₹200", best(r)?.name === "Restaurant E" && best(r).median === 200, best(r));
r = await find();
ok("4 whole city includes both areas, E is cheapest", best(r)?.name === "Restaurant E", best(r));

// 5. Members vs non-members (Restaurant F: Swiggy is cheap only with Swiggy One)
await add(11, "Restaurant F", { Swiggy: 150, Zomato: 400 }, { members: ["Swiggy One"], area: "560999" });
await add(12, "Restaurant F", { Swiggy: 152, Zomato: 402 }, { members: ["Swiggy One"], area: "560999" });
await add(1, "Restaurant F", { Swiggy: 350, Zomato: 400 }, { members: [], area: "560999" });
await add(2, "Restaurant F", { Swiggy: 352, Zomato: 402 }, { members: [], area: "560999" });
await add(3, "Restaurant F", { Swiggy: 120, Zomato: 120 }, { members: null, area: "560999" });   // unknown membership (old row)
r = await find({ area: "560999" });
ok("5 non-member search: F via Swiggy ₹351 (member prices and unknown rows excluded)", best(r)?.app === "Swiggy" && best(r).median === 351, r.restaurants[0]?.apps);
r = await find({ area: "560999", members: ["swiggy"] });
ok("5 Swiggy One search: F via Swiggy ₹151", best(r)?.app === "Swiggy" && best(r).median === 151, r.restaurants[0]?.apps);
ok("5 Zomato in member search still uses non-member prices (₹401)", r.restaurants[0].apps.find(a => a.app === "Zomato")?.median == 401, r.restaurants[0].apps);
ok("5 unknown-membership rows reported, not mixed", r.unknown_membership === 2, r.unknown_membership);

// 6. Stale vs recent
await add(4, "Restaurant G", { Swiggy: 100 }, { dish: "Masala Dosa", variant: "", hours: 24 * 20 });
await add(5, "Restaurant G", { Swiggy: 102 }, { dish: "Masala Dosa", variant: "", hours: 24 * 20 });
await add(6, "Restaurant H", { Swiggy: 130 }, { dish: "Masala Dosa", variant: "", hours: 2 });
await add(7, "Restaurant H", { Swiggy: 132 }, { dish: "Masala Dosa", variant: "", hours: 3 });
r = await find({ dish: "masala dosa", variant: "", days: 7 });
ok("6 last 7 days: only recent H ₹131", r.restaurants.length === 1 && best(r).name === "Restaurant H" && best(r).median === 131, r.restaurants.map(x => x.name));
r = await find({ dish: "masala dosa", variant: "", days: null });
ok("6 all history: older G ₹101 ranks first, with its old date", best(r)?.name === "Restaurant G" && new Date(r.restaurants[0].best.last) < new Date(Date.now() - 19 * 864e5), best(r));
r = await find({ dish: "masala dosa", variant: "", days: 1 });
ok("6 last 24 hours: H only", r.restaurants.length === 1 && best(r).name === "Restaurant H", r.restaurants.map(x => x.name));

// 7. One contributor spamming cannot outweigh others
for (let i = 0; i < 10; i++) await add(8, "Restaurant I", { Swiggy: 50 }, { dish: "Paneer Roll", variant: "" });
await add(9, "Restaurant I", { Swiggy: 200 }, { dish: "Paneer Roll", variant: "" });
await add(10, "Restaurant I", { Swiggy: 210 }, { dish: "Paneer Roll", variant: "" });
r = await find({ dish: "paneer roll", variant: "" });
ok("7 ten ₹50 reports from one person count once: median ₹200 of 3 people", best(r)?.median === 200 && r.restaurants[0].best.contributors === 3 && r.restaurants[0].best.observations === 12, r.restaurants[0]?.best);
ok("7 range still shows lowest single report ₹50", +r.restaurants[0].best.low === 50 && +r.restaurants[0].best.high === 210, r.restaurants[0]?.best);

// 8. Insufficient data
await add(11, "Restaurant J", { Swiggy: 180 }, { dish: "Momos", variant: "" });
r = await find({ dish: "momos", variant: "" });
ok("8 one contributor → returned but graded insufficient", best(r)?.conf === "insufficient" && r.contributors === 1, best(r));
r = await find({ dish: "momos", variant: "", area: "560012" });
ok("8 area search hides single-contributor prices (privacy)", r.restaurants.length === 0, r.restaurants);
r = await find({ dish: "nonexistent dish" });
ok("8 no data → empty, no fabricated rows", r.restaurants.length === 0 && r.observations === 0, r);
// a strong result: 3 people, 5 reports, recent
for (const u of [1, 2, 3]) await add(u, "Restaurant K", { Zomato: 240 }, { dish: "Veg Thali", variant: "" });
for (const u of [1, 2]) await add(u, "Restaurant K", { Zomato: 244 }, { dish: "Veg Thali", variant: "" });
r = await find({ dish: "veg thali", variant: "" });
ok("8 three people, five recent reports → strong", best(r)?.conf === "strong", r.restaurants[0]?.best);
// insufficient never outranks evidenced restaurants
await add(12, "Restaurant L", { Zomato: 10 }, { dish: "Veg Thali", variant: "" });
r = await find({ dish: "veg thali", variant: "" });
ok("8 a ₹10 single report does not beat the evidenced ₹242", best(r)?.name === "Restaurant K" && r.restaurants[1].name === "Restaurant L" && r.restaurants[1].best.confidence === "insufficient", r.restaurants.map(x => [x.name, x.best.confidence]));

// 9. Invalid JSONB price entries are ignored
await db.query(`insert into comparisons (user_id, city, area_key, dish, variant, qty, restaurant, winner, total, saved, totals, members)
  values ($1,'Bengaluru','560012','Egg Roll',null,1,'Restaurant M','x',1,0,'{"Swiggy":"abc","Zomato":null,"magicpin":-5,"Zepto Café":0,"Ownly":"1e9","":120,"EatSure":"140"}'::jsonb,'{}')`, [U(1)]);
await db.query(`insert into comparisons (user_id, city, area_key, dish, variant, qty, restaurant, winner, total, saved, totals, members)
  values ($1,'Bengaluru','560012','Egg Roll',null,1,'Restaurant M','x',1,0,'[1,2,3]'::jsonb,'{}')`, [U(2)]);
r = await find({ dish: "egg roll", variant: "" });
ok("9 only the valid EatSure ₹140 survives", r.restaurants.length === 1 && r.restaurants[0].apps.length === 1 && r.restaurants[0].apps[0].app === "EatSure" && +r.restaurants[0].apps[0].median === 140, r.restaurants[0]?.apps);

// 10. Identical medians
for (const u of [1, 2]) await add(u, "Restaurant N", { Swiggy: 300 }, { dish: "Fish Curry", variant: "" });
for (const u of [3, 4, 5]) await add(u, "Restaurant O", { Zomato: 300 }, { dish: "Fish Curry", variant: "" });
r = await find({ dish: "fish curry", variant: "" });
ok("10 tie at ₹300: both returned with equal medians, better-evidenced O first", r.restaurants.length === 2 && +r.restaurants[0].best.median === 300 && +r.restaurants[1].best.median === 300 && r.restaurants[0].name === "Restaurant O", r.restaurants.map(x => [x.name, x.best.median, x.best.contributors]));

// Quantity
await add(1, "Restaurant A", { Swiggy: 560 }, { qty: 2 }); await add(2, "Restaurant A", { Swiggy: 580 }, { qty: 2 });
r = await find();
ok("qty: 2-portion orders not mixed into 1-portion results", best(r)?.median === 200 && r.restaurants.find(x => x.name === "Restaurant A").best.median == 250, best(r));
r = await find({ qty: 2 });
ok("qty: 2-portion search finds ₹570", best(r)?.median === 570, best(r));

// Discover value stats
const v = (await db.query("select value_stats('Bengaluru', null, 30) as v")).rows[0].v;
ok("value: cheapest for popular dish lists a restaurant + app", v.cheapest_for_popular.length > 0 && v.cheapest_for_popular[0].restaurant && v.cheapest_for_popular[0].app, v.cheapest_for_popular[0]);
const fb = v.cheapest_for_popular.find(x => /chicken biryani/i.test(x.dish) && /full/i.test(x.variant || "") && x.qty === 1);
ok("value: chicken biryani full plate → Restaurant E via Swiggy ₹200", fb?.restaurant === "Restaurant E" && fb?.app === "Swiggy" && +fb?.median === 200, fb);
const mp = v.aggregators.find(a => a.app === "magicpin");
ok("value: magicpin cheapest in its comparisons (A and C)", mp && mp.cheapest === mp.comparisons && mp.comparisons === 4, v.aggregators);
ok("value: best-value restaurants are below typical", v.best_value.every(x => x.below_typical_pct > 0) && v.best_value.length > 0, v.best_value);
ok("value: single-contributor restaurants never appear as best value or consistent", !v.best_value.some(x => x.restaurant === "Restaurant L") && v.best_value.every(x => x.contributors >= 2) && v.consistent.every(x => x.contributors >= 2), v.best_value);
// Privacy: no user ids anywhere in public output
const all = JSON.stringify(await find()) + JSON.stringify(v);
ok("privacy: no contributor ids in any output", !/0000-0000-0000/.test(all));
const priv = await db.query("select has_function_privilege('anon', 'public.deal_observations(text,text,integer)', 'execute') as a, has_function_privilege('anon', 'public.find_deals(text,text,text,text,integer,integer,text[],integer,integer,integer,integer)', 'execute') as b");
ok("privacy: anon cannot call deal_observations, can call find_deals", priv.rows[0].a === false && priv.rows[0].b === true, priv.rows[0]);
console.log(fail ? `${fail} FAILED` : "ALL PASS");
process.exit(fail ? 1 : 0);
