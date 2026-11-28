# Nom Nom

A minimal web page for comparing what food delivery apps in India charge for the same order, with delivery fees, platform fees, GST, discounts and memberships counted.

Live site: https://indranil-sscu.github.io/nom-nom/

## What it does

- **Quick Compare (default):** type the final amount payable at checkout for each app. Two amounts are enough to see which is cheaper, by how many rupees and by what percentage.
- **Detailed breakdown (optional):** item subtotal, delivery fee, platform fee, packaging fee, GST and other charges, discounts, final amount, delivery time and a note.
- **Bill status, shown on every entry:**
  - *Complete*: a final amount, and the breakdown either adds up to it (within ₹1) or every line is filled in (type 0 for none).
  - *Total only*: a final amount without a matching breakdown. The final amount is used.
  - *Incomplete*: some lines but no reliable final amount. Never ranked, never shown as a checkout price.
  A blank line is "not entered", never ₹0.
- **Results ledger:** every app with its final amount, the difference and percentage from the cheapest, delivery fee, other charges and discounts when known, delivery time, status, and when it was entered. Ties are reported as ties; a single price is never called the cheapest.
- **Membership estimates:** if a Swiggy One or Zomato Gold member might come out cheapest, the page shows an *illustrative estimate* that states its assumption (the whole delivery fee waived) and is never part of the ranking. Bills are always taken exactly as the app shows them.
- **Reading bills:** from a screenshot (Tesseract OCR, run on your device; the image is never uploaded) or pasted text. Everything read goes to a review step where each value can be corrected; lines not found are marked, not set to zero.
- **Platform links say where they go:** "Search dish on Swiggy", "Search dish on Zomato", "Open magicpin", "App only — no website", "Find restaurant online".
- **Find a deal:** "What is the cheapest restaurant to order this dish from in my area, and through which app?" Answered from the final checkout prices people near you reported (see below).
- **Discover:** what people near you, in your city or everywhere have ordered and rated, with the number of contributions behind each figure. A separate *Cheapest, not most popular* section ranks by price: the cheapest restaurant for popular dishes, which apps come out cheapest, best-value restaurants, and restaurants that are consistently at or below the typical price. Every list needs at least 3 different people, for a city or an area (see *Privacy rules* below). Reviews are anonymous and filtered for abuse and personal details in the database.
- **Monthly spending:** the History tab totals what you paid each month, from orders saved with *I ordered this* or added with *Log an order* (app, amount, date up to a year back, optional dish and restaurant). It shows this month's total, order count, average order, the change from last month, the last six months and this month by app. An optional monthly budget (kept in this browser) shows what's left or how far over you are.
- **Nothing prefilled:** city, PIN and dish start empty. Your city and PIN aren't saved to your profile; when you save a comparison, its city and area or PIN are saved with it (and used in anonymous local statistics if you're signed in).
- **History and accounts:** save comparisons and orders in the browser, or sign in with Google or an email link to keep them on every device.

## How Find a deal works

All of it runs in the database (`find_deals()` in `migrations/002_find_a_deal.sql`); browsers only ever receive aggregates.

1. **Comparable reports only.** Saved comparisons with the same dish, menu item and quantity, in the same city (and PIN or locality, if given), within the chosen time period (last 24 hours, 7 days, 30 days or all time). Matching ignores capitalisation, extra spaces, Unicode form and trailing punctuation (`norm_name()` in the database); spelling still matters, which is why the Dish, Menu item and Restaurant fields suggest names already reported in the city. Different menu items (half plate, full plate, family pack…) are never merged; when a search finds nothing, other menu items with reports are offered separately. Comparisons flagged *A coupon or offer was applied* are left out.
2. **Per-app prices** are read from each comparison's `totals` JSONB with `jsonb_each_text`. Missing, non-numeric, zero or absurd values are ignored. Comparisons without a restaurant name can't be attributed and are skipped.
3. **One voice per person.** Each contributor's reports for a restaurant on an app are reduced to their own median first, so saving the same order ten times counts once.
4. **Per restaurant and app:** median across contributors (the ranking figure), number of reports, number of people, and how recent the latest report is (*today*, *this week*, *this month*, *earlier*). The lowest and highest single report are returned only with 5 or more people.
5. **Each restaurant's cheapest app** is chosen, and restaurants are ranked by that price. Evidence breaks ties; equal medians are shown as a tie.
6. **Confidence:** *Strong* (5+ people, 5+ reports, latest within 7 days) or *Limited* (3 to 4 people, or fewer reports, or older ones). Anything with fewer than 3 people is never returned. The numbers live in `thresholds.js`.
7. **Freshness:** every figure shows a coarse recency; anything older than the freshness window (a week) is labelled historical.
8. **Memberships:** each comparison now records the memberships the contributor had when saving (`members`). Searches can use non-member prices, prices with your memberships, or both side by side. Member and non-member prices are never pooled; older Swiggy and Zomato reports without membership info aren't used rather than guessed.
9. **Privacy:** see *Privacy rules* below. Contributor ids and individual rows never leave the database; the internal row function can't be called from the API.

Only comparisons saved by signed-in users count. Guest history stays in the browser unless the person chooses to move it into their account after signing in.

## Privacy rules

One set of numbers, kept in [`thresholds.js`](thresholds.js) for the web side and enforced independently in the database (`nomnom_settings()` in migration 006 lists them). `tests/privacy.test.mjs` fails if the two drift apart. The pages' wording (methodology list, footer, privacy and terms pages) is filled from `thresholds.js`.

- Every public figure, for a whole city or for an area, needs at least **3 different people**, and **each person counts once** however many rows they save.
- Public prices are **rounded to the nearest ₹5**. The lowest and highest single report need **5 people**; an average rating needs **5 people** and is rounded to the half star.
- Time periods are fixed (24 hours, 7, 30, 90 days, all time) and windows move on the hour, so results can't be differenced day by day. Recency is a coarse label (*today*, *this week*, *this month*, *earlier*). The browser can't change any threshold or grading number.
- Contributions from accounts **less than 24 hours old** aren't counted yet.
- Entries flagged *A coupon or offer was applied*, whole orders added with *Log an order* (`source = 'log'`), and rows whose names fail the abuse / personal-details filter (`names_public = false`) never reach public figures.
- A review is **hidden** (`review_status = 'pending_review'`) once **3 different signed-in people** report it; authors can't report their own, one account counts once, accounts under 24 hours old can't report, and one account can report 10 reviews a day. It stays hidden, even if edited or cleared and re-posted, until you restore it.
- Reviews filtered by area need 3 different reviewers in that area.
- Row level security limits every signed-in person to their own rows; the anon role has no direct table access; signed-in users can only write the columns the site uses (moderation and system columns are trigger-owned). Public figures come only from `popular_stats`, `value_stats`, `find_deals`, `recent_reviews` and `name_suggestions`.
- Limits on new rows: up to 12 apps per comparison, app names up to 40 characters, prices ₹0–₹1,00,000, 200 saves per account per day.

**What this can't stop:** accounts are free, so someone with several throwaway accounts can still form a "3-person" group around one real person. Rounding, the account-age rule and the fixed periods make that much less precise, not impossible.

## Moderating reviews

Run these in the Supabase SQL Editor (the API roles can't call them):

```sql
select * from public.pending_reviews();                       -- hidden reviews, with their report counts
select public.restore_review('PASTE-THE-ID-HERE');            -- put one back (it must still pass the abuse filter)
delete from public.comparisons where id = 'PASTE-THE-ID-HERE'; -- or remove the entry for good
```

Restoring resets the count: it takes 3 new reports from different accounts to hide it again.

## Deleting accounts

The profile page has **Delete my account**. It calls the edge function in `supabase/functions/delete-account/` (checks the caller's own sign-in token, then deletes that auth user; every row of theirs goes with it through `on delete cascade`). Deploy it once:

```bash
supabase functions deploy delete-account
```

Until it's deployed the button shows a message pointing people to the contact email, which is the fallback route.

## Setting up accounts (Supabase)

Sign-in and saved history use a free [Supabase](https://supabase.com) project. Until `config.js` is filled in, the site runs in guest mode.

1. Create a free project at supabase.com.
2. Open **SQL Editor**, paste the contents of [`schema.sql`](schema.sql) and run it, then run the migrations in order: [`002_find_a_deal.sql`](migrations/002_find_a_deal.sql), [`003_spending.sql`](migrations/003_spending.sql), [`004_privacy_hardening.sql`](migrations/004_privacy_hardening.sql), [`005_review_moderation.sql`](migrations/005_review_moderation.sql), [`006_review_fixes.sql`](migrations/006_review_fixes.sql), [`007_recency_midnight_fix.sql`](migrations/007_recency_midnight_fix.sql), [`008_discover_member_prices.sql`](migrations/008_discover_member_prices.sql). (If you ever re-run 006, run 008 again after it.) (Existing projects: run only the ones you haven't.) This creates the `profiles` and `comparisons` tables with row level security, so each person can only see their own data, plus the functions that serve the anonymous statistics. Everything is safe to run again. Run each migration before publishing the matching site update: the site writes the new columns (`coupon_applied` in 004, `source` in 006) and reads the new response shapes.
3. In **Authentication → URL Configuration**, set **Site URL** to `https://indranil-sscu.github.io/nom-nom/` and add the same URL under **Redirect URLs**.
4. Google sign-in (recommended, so anyone can sign in): see *Turning on Google sign-in* below. The page shows the Google button by itself once the provider is on.
5. In **Project Settings → API**, copy the **Project URL** and the **anon public** key into `config.js`, then commit and push.

The anon key is meant to be public; the row level security policies in `schema.sql` are what protect each person's data. Never put the `service_role` key in this repo.

Supabase's built-in email sender only delivers to members of your Supabase team and allows a few emails per hour, which is why email links fail for most people. Google sign-in avoids this. To keep email links for everyone, add your own SMTP server (for example a free Resend or Brevo account) under **Authentication → Emails → SMTP Settings**.

### Turning on Google sign-in

Free; needs a Google account.

1. Go to [console.cloud.google.com](https://console.cloud.google.com), create a project (for example "Nom Nom").
2. **APIs & Services → OAuth consent screen** (Google Auth Platform → Branding): app name *Nom Nom*, your support email, then under **Audience** choose **External** and **Publish app** so anyone can sign in, not only test users. Only the default scopes (email, profile, openid) are used, so no Google review is needed.
3. **APIs & Services → Credentials → Create credentials → OAuth client ID**, type **Web application**.
   - Authorized JavaScript origins: `https://indranil-sscu.github.io`
   - Authorized redirect URIs: `https://pdmvyujstqqqygwhsstr.supabase.co/auth/v1/callback`
4. Copy the **Client ID** and **Client secret**.
5. In Supabase: **Authentication → Sign In / Providers → Google**, switch it on, paste the Client ID and Client secret, save.

Keep the client secret in Supabase only, never in this repo.

## Files

- `index.html`: the whole app (comparison, sign-in and profile screens)
- `privacy.html`, `terms.html`: the privacy page and the terms
- `config.js`: Supabase project URL and anon key
- `thresholds.js`: the privacy numbers (see *Privacy rules*)
- `fonts/`, `vendor/supabase.min.js`: self-hosted fonts and the Supabase client, so the page makes no request to a font or script CDN (the optional screenshot reader still loads Tesseract.js from jsDelivr when you use it)
- `favicon.svg`, `og-image.png`: tab icon and social preview
- `supabase/functions/delete-account/`: the account-deletion edge function
- `schema.sql`: full database setup (tables, access rules, moderation, stats, Find a deal)
- `migrations/002_find_a_deal.sql`: the Find a deal update on its own, safe to run more than once
- `migrations/003_spending.sql`: guards order dates for *Log an order* and removes home city and PIN from profiles
- `migrations/004_privacy_hardening.sql`: the privacy floor, coarse recency, coupon exclusion, name matching, suggestions, and closes direct anon access
- `migrations/005_review_moderation.sql`: three-report hiding, `pending_review`, and the operator's restore tools
- `migrations/006_review_fixes.sql`: fixes from the critical review (column lockdown, report limits, rounding, fixed periods, per-person counting, name filter, row limits, faster queries)
- `migrations/007_recency_midnight_fix.sql`: fixes the "today" label for the first half hour after midnight in India
- `migrations/008_discover_member_prices.sql`: member prices in Discover's price lists (same rule as Find a deal)
- `tests/`: `npm install && npm test` runs the bill-calculation, ranking (migration 002 baseline), spending, and privacy and moderation tests (the schema and every migration loaded into an in-memory Postgres via PGlite). The site itself has no dependencies.

## Why prices aren't fetched automatically

Delivery apps don't offer a public price feed and price by exact address and account, so the page relies on what you see in each app at checkout.

## Data and compatibility

Price entries kept in the browser use `{ mode, pay, item, delivery, platform, packaging, gst, off, eta, note, at, src }`. Entries saved by earlier versions (`{ item, delivery, fees, off }`) are upgraded when the page loads: the combined `fees` becomes `gst` ("GST and other charges"). Because those entries have no final amount, they show as *Incomplete* until one is added, rather than being treated as verified totals. Saved history is unchanged.

All amounts go through one function, `billOf()`, which decides the status and payable amount used by the ranking, the ledger, the order log and the mobile summary bar.

## Accessibility

The accent `#D94E28` is used for rules and bars (3.9:1 on the paper background). Text and filled buttons use `#C43E1F` (4.8:1 on paper, 5.2:1 with white text). The cheapest option and every bill status are labelled in words as well as colour. All inputs have labels, controls are at least 44px tall, and focus is visible.

## Hosting

Static files only, so it runs on GitHub Pages. Supabase is optional; without `config.js` values the site works in guest mode.
