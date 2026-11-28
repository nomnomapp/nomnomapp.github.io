// Bill calculation tests: extracts the calculation block from index.html and checks statuses, ranking, ties and input cleaning. Run: npm test
import fs from "fs"; import path from "path"; import { fileURLToPath } from "url";
const html = fs.readFileSync(path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../index.html"), "utf8");
const block = html.slice(html.indexOf("  // ---------- Bills: one model, one calculation ----------"), html.indexOf("  // ---------- State ----------"));
const test = new Function(block + `
let state = { prices: {} };
const appList = () => ["swiggy","zomato","magicpin","zepto"].map(id => ({ id, name: id }));
const isOn = () => true;
const out = [];
const ok = (name, cond) => out.push([name, !!cond]);
state.prices = { swiggy: { mode: "quick", pay: 359 }, zomato: { mode: "quick", pay: 419 } };
let r = ranking(); ok("quick compare ranks two final amounts", r.priced.length === 2 && r.priced[0].a.id === "swiggy");
ok("14.3% for 60 of 419", pct(60, 419) === "14.3");
ok("partial breakdown without final amount is incomplete", billOf({ mode: "detail", item: 300, delivery: 40 }).status === "incomplete");
ok("every line entered (zeros included) is complete", billOf({ mode: "detail", item: 300, delivery: 0, platform: 0, packaging: 0, gst: 15, off: 0 }).payable === 315);
ok("lines that match the final amount are complete", billOf({ mode: "detail", item: 345, delivery: 116, gst: 56.03, pay: 517 }).status === "complete");
ok("lines that don't match are total only, final amount used", billOf({ mode: "detail", item: 345, delivery: 16, gst: 56.03, pay: 517 }).payable === 517);
ok("discount larger than the bill is not a price", billOf({ mode: "detail", item: 100, delivery: 0, platform: 0, packaging: 0, gst: 0, off: 150 }).payable === null);
state.prices = { swiggy: { mode: "quick", pay: 359 }, zomato: { mode: "quick", pay: 359 } };
ok("ties detected", ranking().tied.length === 2);
ok("old saved entries upgrade, blanks stay blank", billOf({ item: 349, delivery: "", fees: "", off: "" }).status === "incomplete");
ok("12.3.4 is cleaned to 12.3", cleanAmount("12.3.4") === "12.3");
return out;`);
let fail = 0;
for (const [name, pass] of test()) { console.log((pass ? "PASS " : "FAIL ") + name); if (!pass) fail++; }
console.log(fail ? fail + " FAILED" : "ALL PASS"); process.exit(fail ? 1 : 0);
