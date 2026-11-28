# Nom Nom

A minimal web page for comparing what food delivery apps in India charge for the same order, with delivery fees, platform fees, GST, discounts and memberships counted.

Live site: https://indranil-sscu.github.io/nom-nom/

## What it does

- Pick a city (Bengaluru, Kolkata, Kalyani, Mumbai, Delhi NCR, Hyderabad, Chennai, Pune, or any other) and the apps that serve it: Swiggy, Zomato, magicpin, Zepto Café, Ownly, Swish, or ones you add.
- Jump to each app's search for your dish or restaurant.
- Fill each app's bill from a screenshot (read on your device by [Tesseract](https://github.com/naptha/tesseract.js), a free open-source text-recognition model), by pasting the bill text, or by typing.
- See the cheapest total, a to-scale ranking of every app, and whether a Swiggy One or Zomato Gold membership would change the winner.
- Save comparisons to learn which app is usually cheapest in your city and how much you've saved.
- Log what you ordered and rate it from 1 to 5 stars, now or once it arrives.
- **Discover**: what people near you (by PIN or locality), in your city or everywhere are eating, top restaurants, the usual price for a dish, which app wins comparisons most often, and the latest reviews. Built from signed-in users' orders; only counts and averages are shared, and area lists need at least 2 different people.
- **Reviews** are anonymous and screened in the database before anyone sees them: abusive words and slurs (English, Hindi and Bengali, including disguised spellings like f*ck or b1tch), phone numbers, emails, links and @mentions are hidden automatically. Two reports from different people hide a review, and each person can post up to 20 a day. Add words to the `blocked_terms` table to extend the filter.
- Sign in (email link or Google) to keep a profile (name, home city, area, memberships) and your history on every device. Without an account it works as a guest and keeps history in the browser.

## Setting up accounts (Supabase)

Sign-in and saved history use a free [Supabase](https://supabase.com) project. Until `config.js` is filled in, the site runs in guest mode.

1. Create a free project at supabase.com.
2. Open **SQL Editor**, paste the contents of [`schema.sql`](schema.sql) and run it. This creates the `profiles` and `comparisons` tables with row level security, so each person can only see their own data, plus the `popular_stats` function that serves the anonymous rankings. It's safe to run again after updates.
3. In **Authentication → URL Configuration**, set **Site URL** to `https://indranil-sscu.github.io/nom-nom/` and add the same URL under **Redirect URLs**.
4. Optional, for Google sign-in: enable the Google provider under **Authentication → Providers**, then set `google: true` in `config.js`.
5. In **Project Settings → API**, copy the **Project URL** and the **anon public** key into `config.js`, then commit and push.

The anon key is meant to be public; the row level security policies in `schema.sql` are what protect each person's data. Never put the `service_role` key in this repo.

Supabase's built-in email sender allows only a few sign-in emails per hour. For more users, add your own SMTP server under **Authentication → Emails**.

## Files

- `index.html`: the whole app (comparison, sign-in and profile screens)
- `config.js`: Supabase project URL and anon key
- `schema.sql`: database tables, access rules and the public stats function

## Why prices aren't fetched automatically

Delivery apps have no public price APIs and price by exact address and account, so the page relies on what you see in each app at checkout.
