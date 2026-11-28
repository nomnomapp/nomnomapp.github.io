# Cheapest Plate

A minimal web page for comparing what food delivery apps in India charge for the same order, with delivery fees, platform fees, GST, discounts and memberships counted.

## What it does

- Pick a city (Bengaluru, Kolkata, Kalyani, Mumbai, Delhi NCR, Hyderabad, Chennai, Pune, or any other) and the apps that serve it: Swiggy, Zomato, magicpin, Zepto Café, Ownly, Swish, or ones you add.
- Jump to each app's search for your dish or restaurant.
- Fill each app's bill by typing, pasting the bill text, or (in the Claude-hosted version) uploading a screenshot.
- See the cheapest total, a to-scale ranking of every app, and whether a Swiggy One or Zomato Gold membership would change the winner.
- Save comparisons to learn which app is usually cheapest in your city and how much you've saved.

## Using it

Open `index.html` in a browser, or visit the GitHub Pages site for this repo. Everything runs in the page; prices and history are stored in your browser.

Screenshot reading and cross-device history sync work only in the Claude-hosted version of the page. The standalone version falls back to pasted bill text and browser storage.

## Why prices aren't fetched automatically

Delivery apps have no public price APIs and price by exact address and account, so the page relies on what you see in each app at checkout.
