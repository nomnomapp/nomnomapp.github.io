// Spending migration tests: order dates are guarded and saved home addresses are removed. Run: npm test
import { PGlite } from "@electric-sql/pglite";
import fs from "fs";
import { fileURLToPath } from "url"; import path from "path";
const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const db = new PGlite();
await db.exec(`create schema auth; create table auth.users (id uuid primary key);
  create function auth.uid() returns uuid language sql stable as 'select null::uuid';
  create role anon; create role authenticated;`);
const U = "00000000-0000-0000-0000-000000000001";
// An existing project: the original tables with a saved home address, then the migrations.
await db.exec(fs.readFileSync(repo + "/schema.sql", "utf8").split("-- Nom Nom 003")[0]);
await db.query("insert into auth.users values ($1)", [U]);
await db.query("insert into profiles (id, home_city, area) values ($1, 'bengaluru', '560012')", [U]);
const mig = fs.readFileSync(repo + "/migrations/003_spending.sql", "utf8");
await db.exec(mig); await db.exec(mig); // safe to run twice
let fail = 0;
const ok = (name, cond, got) => { console.log((cond ? "PASS " : "FAIL ") + name + (cond ? "" : "\n     got: " + JSON.stringify(got))); if (!cond) fail++; };
const p = (await db.query("select home_city, other_city, area from profiles where id = $1", [U])).rows[0];
ok("saved home city and PIN removed", p.home_city === null && p.area === null && p.other_city === null, p);
const ins = async (when) => (await db.query(`insert into comparisons (user_id, city, winner, total, ordered_from, price, created_at)
  values ($1, 'Kolkata', 'Swiggy', 300, 'Swiggy', 300, ${when}) returning id, created_at`, [U])).rows[0];
const age = (t) => (Date.now() - new Date(t).getTime()) / 864e5;
let r = await ins("now() - interval '20 days'");
ok("past date within a year is kept", Math.abs(age(r.created_at) - 20) < 0.01, r.created_at);
const keep = r;
r = await ins("now() + interval '3 days'");
ok("future date becomes now", Math.abs(age(r.created_at)) < 0.01, r.created_at);
r = await ins("now() - interval '3 years'");
ok("date older than a year is capped at one year", Math.abs(age(r.created_at) - 365) < 1.5, r.created_at);
r = await ins("default");
ok("no date means now", Math.abs(age(r.created_at)) < 0.01, r.created_at);
await db.query("update comparisons set created_at = now(), rating = 4 where id = $1", [keep.id]);
r = (await db.query("select created_at, rating from comparisons where id = $1", [keep.id])).rows[0];
ok("editing a row can't move its date", +new Date(r.created_at) === +new Date(keep.created_at) && r.rating === 4, r);
console.log(fail ? `\n${fail} failed` : "\nAll spending tests passed");
process.exit(fail ? 1 : 0);
