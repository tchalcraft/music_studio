# Port parity inventory: what music_studio does today

- **Date:** 2026-12-07
- **Basis:** read from `main` @ `c9a6ed1`. Read only, not run.
- **Purpose:** the behaviour checklist the Effect/Cloudflare port must reproduce. Paths are repo-relative.
- **Companion docs:** research in [`2026-12-07-cloudflare-effect-port.md`](2026-12-07-cloudflare-effect-port.md). Design in [`../superpowers/specs/2026-12-07-cloudflare-effect-port-design.md`](../superpowers/specs/2026-12-07-cloudflare-effect-port-design.md).

## 1. Routes and plugs

Endpoint plug order (`lib/music_studio_web/endpoint.ex`):
1. Plug.Static (assets, fonts, images, favicon, robots.txt), before any guard.
2. Health, `GET`/`HEAD /up`, with no DB access.
3. OriginGuard.
4. ScannerBlock.
5. Parsers, caching the raw body for the Stripe webhook only.
6. Session: `_music_studio_key`, signed but not encrypted, `SameSite=Lax`.
7. Router.

| Method | Path | Handler | Auth |
|---|---|---|---|
| GET | `/` | HomeLive | FormGuard on_mount |
| GET | `/book` | BookingLive | none |
| GET | `/book/manage/:token` | BookingManageLive | the token |
| GET | `/invoices/:id/pay`, `/success`, `/cancel` | InvoicePayLive | UUID in the URL |
| POST | `/webhooks/stripe` | StripeWebhookController | Stripe signature |
| any | `/cms` | Beacon LiveAdmin | AdminAuth (basic auth) |
| any | `/*` | Beacon site `:music_studio` | none |
| dev | `/dev/dashboard`, `/dev/mailbox` | LiveDashboard, Swoosh preview | dev only |

- **OriginGuard** (`plugs/origin_guard.ex`, plus `on_mount` in `lib/music_studio_web.ex:56`): checks `x-origin-auth` against `ORIGIN_AUTH_SECRET` with a constant-time compare and returns 403 on a mismatch. When the secret is unset, requests pass through.
- **ScannerBlock** (`plugs/scanner_block.ex:14`): returns 404 for `*.php`, `/wp-`, `/.env`, `/.git`, `/_next`, `/xmlrpc`, `/cgi-bin`, `/vendor`, `/phpmyadmin` and `/pma`.
- **AdminAuth:** fails closed. It sets an `admin_authenticated` session flag.
- **LogRedactor:** replaces `/book/manage/<token>` with `[FILTERED]` in every log line.

## 2. Pages

### BookingLive (`live/booking_live.ex`)

The steps are Lesson → Schedule → Details → Confirmed.

- **Single booking:**
  - A month grid covers today through today+62 days. Picking a day and then a time leads to the Details step.
  - If the slot is taken, the flash reads "Sorry — that time was just taken" and the visitor goes back to Schedule.
- **Recurring booking (weekly or biweekly):**
  - The visitor picks a weekday and time from a representative week.
  - The start date defaults to the first such weekday after tomorrow. It is clamped to the last such weekday on or before June 30.
  - The end is either "School year" (the term end) or "Pick your dates", clamped to [start + interval, last occurrence].
  - `preview_series` reruns on every change.
- **Details step:**
  - Name and email are required. Phone is optional.
  - Turnstile widget. `FormGuard.check` allows 5 submissions per hour per IP per form, then calls Turnstile.
- **Series errors:** any series error other than a contact-field error, including a slot race, shows the generic "Something went wrong" flash.

### BookingManageLive (`live/booking_manage_live.ex`)

The token resolves to either a series or a single lesson. An unknown token shows "Booking not found."

- **Series:**
  - Lists upcoming lessons.
  - Skip one lesson: emails the visitor.
  - Pause: cancels up to 4 scheduled lessons from the next one onward, with no email.
  - Cancel the series: no email.
- **Single lesson:**
  - Cancel: emails the visitor.
  - "Pick a new time": shows slots for the next 21 days, then reschedules and sends a reschedule email.

### HomeLive (`live/home_live.ex`)

- **Sections:** hero, about, lessons & rates, booking CTA, inquiry form.
- **Hard-coded rates:** 60 min $70, 45 min $50, 30 min $35.
- **Inquiry form:**
  - Name is required, up to 100 characters.
  - Email is checked against a regex and downcased.
  - Instrument is one of voice, piano or guitar.
  - Message is optional, up to 2000 characters.
  - Live validation, then FormGuard, then `Leads.create_lead`, then an email to the studio with reply-to set to the lead.
  - The visitor gets no email. A failed email does not stop the confirmation.

### InvoicePayLive (`live/invoice_pay_live.ex`)

- Shows the amount due.
- "Pay now" creates a Stripe Checkout Session and redirects to it.
- `/success` and `/cancel` only display a message. The webhook does the fulfilment.

### Sitemap and robots

- `priv/static/robots.txt` is fully commented out, so it allows everything.
- No sitemap code was found. The runbook says Beacon serves `/sitemap.xml`; this is unverified.

## 3. Domain rules

### Scheduling

Code: `lib/music_studio/scheduling.ex`, `scheduling/availability.ex`, `scheduling/recurrence.ex`. Config: `config/config.exs:108–132`.

- **Constants:** time zone `America/Vancouver`. 30-minute grid. 15-minute buffer. 24 hours' minimum notice. Monday–Friday, 14:00–21:00 local, and a lesson must end by 21:00.
- **Availability:**
  - Working blocks are converted to UTC separately for each date, so DST is handled.
  - Booked lessons are padded by ±1 day when searching.
  - Every occurrence of an active or paused series is held, including skipped weeks.
  - The grid is aligned to the UTC epoch.
  - Starts before now+24h are dropped. Overlaps with the buffered intervals are dropped (half-open).
  - The result is sorted and deduplicated.
  - Instrument is ignored, because there is one teacher's time.
- **Series preview:** each occurrence is at the same local time every 1 or 2 weeks. An occurrence is "bookable" if it is in the availability set, otherwise "conflicted". The term ends on the next June 30.
- **create_series:** runs in one transaction.
  - Upserts the student by case-insensitive email. The first word of the name becomes `first_name`; status is `prospective`.
  - Creates one enrollment, with a token.
  - Creates one lesson per bookable occurrence, each with its own token.
- **create_booking, reschedule_booking, add_series_lesson:**
  - **The server does not re-check working hours, the grid, notice or the buffer.** Overlap is caught only by the DB constraint `lessons_no_overlap`.
  - The teacher is the first active one, chosen non-deterministically.
- **Manage token:** 24 random bytes, base64url without padding. Stored in plaintext under a unique index. No expiry.
- **Side effects:** each one is best-effort and runs inline (`side_effect/1`). Google Calendar insert, update and delete. The visitor email (with ICS only for a single booking). The studio email. Analytics events.
- **ICS** (`scheduling/ics.ex`):
  - `VCALENDAR` 2.0, `METHOD:REQUEST`, `UID` = lesson UUID.
  - Times are in UTC `Z`.
  - Text values are escaped. `ORGANIZER` carries a `CN`. `ATTENDEE` has `RSVP=TRUE`.
  - CRLF line endings, no `SEQUENCE`.
- **Time-zone traps:**
  - 14:00–21:00 PT is 21:00–04:00 UTC in PDT and 22:00–05:00 UTC in PST.
  - An ambiguous time resolves to the earlier instant; a time in a DST gap resolves to the later one.

### Billing

Code: `billing.ex`, `billing/checkout.ex`, `billing/stripe.ex`.

- **Checkout:** `mode=payment`, one line item for the invoice subtotal, no tax.
- **Webhook:**
  - HMAC-SHA256 over `"t.payload"`, 300 s tolerance, multiple `v1` values accepted.
  - Handles only `checkout.session.completed`.
  - Idempotent on the session id, using a partial unique index.
  - Fulfilment runs in one transaction: insert the Payment, mark the invoice paid, set `tax_cents` and `total_cents`.
  - Responses: 400 for a bad signature, 200 for permanent errors, 500 for transient errors.
- **Gaps:**
  - Void or deleted invoices can still be paid.
  - Nothing blocks a second payment.

### Leads, CRM, Catalog, Teaching, Analytics

- **Lead changeset** (`leads/lead.ex:36–47`): trims and downcases fields. Status defaults to `new`.
- **CRM:** campaigns and touchpoints have no UI. `convert_lead_to_student` is never called.
- **Catalog:** soft-deleted rows are excluded. Instrument slugs must match `^[a-z0-9-]+$`.
- **Analytics events:** `lead_created`, `lead_converted`, `invoice_created`, `invoice_paid`, `lesson_booked`, `lesson_cancelled`, `lesson_rescheduled`, `series_booked`, `series_cancelled`, `series_paused`. These are written best-effort to `events`.

## 4. Data model (kept as is; no data migration)

- **Keys:** UUIDv7 primary keys (`lib/music_studio/schema.ex`), except `leads`, which uses a bigint key. Timestamps are `utc_datetime_usec`. Most tables have `deleted_at`.
- **Tables:**
  - `leads`, `teachers`, `locations`, `instruments` (slug unique), `offerings`, `guardians`
  - `students` (`last_name` nullable)
  - `enrollments` (recurrence fields, `booking_token` unique)
  - `lessons`: `booking_token` unique, `google_event_id`, plus the gist exclusion constraint `lessons_no_overlap` from migration `20260901120000`
  - `invoices`, `invoice_line_items`, `payments` (partial unique index on the Stripe session id)
  - `campaigns`, `touchpoints`, `events`
- **Views:** `analytics_lesson_facts` (its `student_name` is NULL for students with a single name) and `analytics_funnel`.
- **Beacon tables:** created by `Beacon.Migration.up()`. **The published pages exist only in the prod DB, not in git.**
- **Seeds** (`priv/repo/seeds.exs`): teacher Tristan, location "Studio", the instruments voice, piano and guitar, and offerings of 60/45/30 minutes at 7000/5000/3500 cents CAD.

## 5. Integrations and config

- **Resend** (Swoosh, `runtime.exs:90–94`): booking email (HTML + text, `lesson.ics`), cancel, reschedule and series emails, and the inquiry email.
  - Env: `RESEND_API_KEY`, `BOOKING_FROM_EMAIL`, `INQUIRY_FROM_EMAIL`, `INQUIRY_TO_EMAIL`.
- **Turnstile** (`lib/music_studio/turnstile.ex`): calls siteverify with a 5 s timeout. It **fails open** on network and 5xx errors and is disabled when the secret is blank.
  - Env: `TURNSTILE_SITE_KEY`, `TURNSTILE_SECRET_KEY`.
- **Rate limit** (`rate_limit.ex`, `form_guard.ex`): Hammer on ETS, keyed by `"form:ip"`, 5 per hour. The IP comes from `cf-connecting-ip`, falling back to the peer address.
- **Google Calendar** (`scheduling/google_calendar.ex`, `google_auth.ex`): a service-account RS256 JWT, **minted on every call**, sent with `sendUpdates=none`. `list_events` is never called.
  - Env: `GOOGLE_SERVICE_ACCOUNT_KEY`, `GOOGLE_AVAILABILITY_CALENDAR_ID`, `GOOGLE_TARGET_CALENDAR_ID`.
- **Stripe** (`billing/stripe.ex`):
  - Env: `STRIPE_SECRET_KEY` (boot fails without it), `STRIPE_PUBLISHABLE_KEY`, `STRIPE_WEBHOOK_SECRET`.
- **Other env:**
  - Database: `DATABASE_URL`, `POOL_SIZE`.
  - Phoenix: `SECRET_KEY_BASE`, `PHX_HOST`, `PORT`.
  - Admin and origin: `ADMIN_USER`, `ADMIN_PASSWORD`, `ORIGIN_AUTH_SECRET`.
  - Site links: `WEBSITE_URL`, `SOCIAL_INSTAGRAM_URL`, `SOCIAL_FACEBOOK_URL`, `SOCIAL_YOUTUBE_URL`.
  - The studio identity is in `config/config.exs`.
- **Neon** (`runtime.exs:117–134`): `verify_peer` TLS and `prepare: :unnamed`.
- **Deploy:**
  - The Docker `CMD` is `migrate && seed && server`, which adds to the cold start.
  - `render.yaml` sets `healthCheckPath: /up`.
  - CI runs `mix precommit`. Bombadil runs weekly against the live site.
- **Cloudflare (dashboard only):**
  - Full (strict) TLS.
  - WAF scanner paths and a method allow-list.
  - A rate limit on `/book*` and `/live*`.
  - A transform rule that adds `x-origin-auth`.
- **Not used in code:** R2 keys.
- **No background work:** no Oban, cron or GenServers. PubSub is started but nothing uses it.

## 6. Tests (the behavioural spec to port)

- **ExUnit:** 39 files with 166 tests.
  - Explicit-value cases worth porting first: `recurrence_test`, `ics_test`, `email_template_test`, `availability_test`, `preview_series_test`, `create_series_test`, `series_manage_test`, `booking_live_recurring_test`, `stripe_webhook_controller_test`, `form_guard_test`, `origin_guard_test`, `security_plugs_test`, and `booking_db_test` (exclusion constraint).
- **StreamData:** one property, `availability_property_test.exs:69`. It checks grid alignment, that each slot sits inside a block, minimum notice, no overlap with buffered intervals, and that slots are sorted and unique.
- **Bombadil e2e:** `e2e/specs/{inquiry,booking,booking_mobile}.spec.ts`. Two selectors are stale: `booking.spec.ts` clicks `button[phx-click="next"]`, which doesn't exist, and its "no times" regex doesn't match the "No open times" copy.

## 7. Port risks, ranked

1. The server doesn't validate booking times; only the UI does.
2. Google token minted per call, with per-lesson inserts. A series makes about 60 or more outbound calls, which **breaks the Workers 50-subrequest limit**.
3. "Pause up to a month" is really 4 lessons.
4. Copy disagrees with code: the 24-hour cancellation notice, "through June 30" shown for custom ends, "billed monthly", and the alternates follow-up.
5. Void and deleted invoices can be paid.
6. Instrument is ignored in availability, and the teacher is chosen non-deterministically.
7. Reschedule and cancel emails carry no updated ICS. A reschedule overwrites the Google event description.
8. DST: compute each date's offset; never use a fixed offset.
9. Turnstile fails open. The rate limit is single-node memory.
10. Analytics `student_name` is NULL for single-name students.
11. The session cookie is signed, not encrypted.

Doc drift to fix separately: `docs/runbook.md` lines 91–97, 166–168 and 256 are stale on `/cms` auth, Neon TLS and Cloudflare.
