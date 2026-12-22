# Analytics & Marketing

How the app records behavioral analytics and what SEO/marketing scaffolding exists. This
documents the current (stub-level) implementation and what's deliberately deferred.

---

## Analytics

### The event stream

Analytics is an **append-only event stream** plus SQL reporting views. The data model
(`MusicStudio.Analytics`, `MusicStudio.Analytics.Event`, table `events`) predates this doc;
it maps cleanly onto a lakehouse fact table.

Every event is a generic activity-stream row:

| Field | Meaning |
|-------|---------|
| `verb` (required) | what happened — snake_case, e.g. `lesson_booked` |
| `subject_type` (required) | the entity kind acted on — singular string, e.g. `"lesson"` |
| `subject_id` | the entity's id (stringified — works for UUIDv7 or the bigint lead) |
| `actor_type` / `actor_id` | who acted (optional) |
| `occurred_at` | event time (defaults to now) |
| `metadata` | free-form JSONB map |

Single write path: **`MusicStudio.Analytics.record_event/1`**. It's called **best-effort** at
domain hook points — a failed event insert is rescued/logged and never fails or crashes the
real action (bookings, payments, lead capture still succeed if analytics is down).

### Events emitted today

| Verb | Subject | Emitted from |
|------|---------|--------------|
| `lead_created` | `lead` | `Leads.create_lead/1` |
| `lead_converted` | `lead` | `CRM.convert_lead_to_student/2` |
| `lesson_booked` | `lesson` | `Scheduling.create_booking/1` |
| `series_booked` | `enrollment` | `Scheduling.create_series/*` |
| `lesson_cancelled` | `lesson` | `Scheduling.cancel_booking/1` |
| `lesson_rescheduled` | `lesson` | `Scheduling.reschedule_booking/2` |
| `series_paused` | `enrollment` | `Scheduling.pause_series/2` |
| `series_cancelled` | `enrollment` | `Scheduling.cancel_series/1` |
| `invoice_created` | `invoice` | `Billing.create_invoice/1` |
| `invoice_paid` | `invoice` | `Billing.Checkout.fulfill_session/1` |

Adding a new event = one best-effort `Analytics.record_event/1` call at the success path of
the operation, following the pattern already in those modules (Scheduling uses its
`side_effect/1` helper; Leads/CRM/Billing use a small local `best_effort_emit/1`).

### Reading the data

Two SQL views (created in migrations) give BI-shaped reads decoupled from the normalized tables:

- **`analytics_lesson_facts`** — lessons joined to students/teachers/instruments/offerings.
- **`analytics_funnel`** — leads grouped by source/status/instrument with conversion counts.

Accessors: `Analytics.lesson_facts/0`, `Analytics.funnel/0`, plus `list_events/1` and
`list_events_for/2` on the raw stream. The `events` table + views are the intended export
surface for a future lakehouse/BI pipeline (e.g. Databricks).

### Deliberately deferred

- No scroll or click tracking, and no third-party analytics beyond the Google tag below
  (no Mixpanel, Segment or other pixels).
- No cookie-consent banner yet. The Google tag sets cookies, so revisit this and the privacy
  policy (R4 of the redesign plan) before the tag is enabled in production.

### Google tag (GA4 + Google Ads conversions)

`MusicStudioWeb.Tracking` renders the gtag loader in the root layout **only when**
`GA4_MEASUREMENT_ID` or `GOOGLE_ADS_ID` is set (`config :music_studio, :google_tags`, read in
`config/runtime.exs`; unset in dev/test, so no Google script loads) **and** the page opted in.
The labels never make it render; they only add the Ads conversion hits. Both configs set
`send_page_view: false`; page views are sent by `assets/js/tracking.js` on LiveView navigation.

**Which pages carry the tag.** It renders only for LiveViews that call `Tracking.enable/1` in
`mount/3` (today `/`, `/piano-lessons` and `/book`), and only inside the `:public_tracked` live_session in
`router.ex`. The root layout re-renders only on a full page load, so the token/id pages
(`/book/manage/:token`, `/invoices/:id/pay*`) sit in a separate `:private` live_session:
navigating across the boundary forces a full load, and the tag drops off. **A page whose URL
carries a token or id must never call `Tracking.enable/1` or join `:public_tracked`.**

**URL redaction.** Every `page_location` Google receives (both `gtag('config')` calls and each
`page_view` / conversion event) is origin + path plus only these query params, in their original
order: `gclid gbraid wbraid utm_source utm_medium utm_campaign utm_term utm_content`. Nothing
else from the query, and never the hash. GA4 reads the ad-click ids and UTM tags from
`page_location` to attribute a session to its campaign, so those must survive. The list lives in
`Tracking.campaign_params/0` and is mirrored by `CAMPAIGN_PARAMS` in `tracking.js` (a test keeps
them in sync). Events carry their own `page_location`, which overrides the one pinned at first
load, so a booking after live navigation is attributed to `/book`, not the landing page.

| Event | Fired from | Params |
|-------|-----------|--------|
| `page_view` | `phx:page-loading-stop` (initial, patch, redirect) | page location, path, title |
| `booking_confirmed` (primary conversion) | `BookingLive` success branches (single and series) | `instrument`, `lesson_length_min`, `cadence` (`once`/`weekly`/`biweekly`), `value` (per-lesson CAD), `currency` |
| `enquiry_submitted` (secondary) | `HomeLive.create_lead/2` success | `instrument` |

When `GOOGLE_ADS_BOOKING_LABEL` / `GOOGLE_ADS_ENQUIRY_LABEL` is set, the matching event also
sends an Ads `conversion` hit. A series counts as one conversion. `value` comes from the active
offering's price and is omitted if none matches.

**No PII rule:** no name, email, phone or message is ever sent in an analytics event or rendered
into the tag markup. `Tracking.track/3` builds params from an explicit allowlist, so call sites
can't add fields.

---

## Marketing & SEO

### Per-page meta / Open Graph / Twitter — `MusicStudioWeb.SEO`

`lib/music_studio_web/components/seo.ex` renders, into every page's `<head>` (via the root
layout): a meta `description`, Open Graph (`og:title/description/type/url/image`), Twitter
`summary_large_image` card, and an optional canonical link. It ships **site-wide defaults**
(studio name, an in-person voice/piano/guitar description, the production URL, and the teacher
photo as the default `og:image`) so every page is covered, with **per-page overrides** via
assigns: set `@meta_description`, `@og_title`, `@og_image`, `@og_type`, or `@canonical_url` in a
LiveView's `mount`/`render` to override a default.

> `/piano-lessons` (`PianoLessonsLive`) is the first page with an override: it sets
> `@meta_description`. Every other LiveView still uses the defaults; a distinct description for
> `/book` is the natural next step for page-specific SEO.

### Canonical URLs and sitemaps

`/`, `/book` and `/piano-lessons` each set `@canonical_url` (via `SEO.canonical_url/1`, built from
`SITE_URL`) in `mount`, so the page emits `<link rel="canonical">` and a matching `og:url`. The
canonical never carries a query string: `/book?instrument=piano` canonicalizes to `/book`.

Two sitemaps exist. Beacon serves `/sitemap.xml` for its CMS pages. The hand-built LiveView pages
are in `/sitemap-pages.xml` (`SitemapController`, route declared before the Beacon catch-all).
`priv/static/robots.txt` is served by `Plug.Static`, so it wins over Beacon's robots, and lists
both sitemaps. Beacon's `sitemap_index.xml` and generated robots only exist behind
`Beacon.ProxyEndpoint`, which this app doesn't use.

**Owner step:** submit `https://tristanchalcraftmusic.com/sitemap-pages.xml` in Google Search
Console (Indexing, Sitemaps). Add a page to `@paths` in `SitemapController` when you add a new
public page.

### Structured data (JSON-LD)

The root layout also emits a `MusicSchool` schema.org block (name, description, url, image,
`address`, `areaServed` = White Rock, BC, `priceRange`), which helps search engines render a rich
result. `address` is a `PostalAddress` (`streetAddress`, `addressLocality`, `addressRegion`,
`addressCountry`) built from `Scheduling.studio_address_parts/0`, the same config
(`studio_address_parts` in `config/config.exs`) the homepage block and the emails use.

### Sitemap & robots

**Beacon serves these automatically.** `beacon_site "/"` registers `/sitemap.xml`,
`/robots.txt`, and `/sitemap_index.xml` for the site — no custom route needed. Caveat: those
list published **Beacon** pages; the hand-built `/` and `/book` (LiveViews, not CMS pages) are
**not** in the sitemap yet. Closing that is a small follow-up — either extend Beacon's sitemap,
or the gap resolves naturally if/when the marketing pages move into Beacon (see the runbook's
"Beacon: when & how to use it").

### Lead capture (existing)

The inquiry form (`/`, `MusicStudio.Leads`) persists a `Lead` and best-effort emails the owner
(`Leads.Notifier`); it now also emits a `lead_created` analytics event. Known UX gaps (no
visitor confirmation email, no CRM auto-reply/tracking) are catalogued in
[`user-journey.md`](user-journey.md).

### Deliberately deferred

- Dynamic/generated OG images (currently the single teacher photo for all pages).
- Per-page meta overrides in each LiveView (defaults only for now).
- A custom sitemap that includes the hand-built pages (relying on Beacon's for now).
- Any paid-marketing / campaign attribution (the `analytics_funnel` view + `source` field on
  leads is the hook when that's wanted).
