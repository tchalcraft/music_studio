# Design: Cloudflare Migrate, porting music_studio to Effect TypeScript on Cloudflare Workers (free tier)

Date: 2026-12-07
Status: **ON HOLD (2026-12-07).** The owner moved Render to the paid Starter tier ($7/mo) to fix the cold starts, and kept this as the **Cloudflare Migrate** plan for later. If it resumes, Task 0 (spike) gates everything else.
Branch: `explore/cloudflare-effect`
Tracks: Fizzy #42 (phase card). GitHub #26 (Task 0 spike, the gate), #27–#42 (Tasks 1–16, label `cloudflare-migrate`), and #43–#50 (parity gaps, fixed separately).
Plan: `docs/superpowers/plans/2026-12-07-cloudflare-effect-port.md`

## Context

Production runs on **Render free (Docker)**. The service sleeps after 15 idle minutes, and waking it takes about 80 s. The wake time is the container start, the BEAM boot, and `migrate && seed` against Neon on every start (`Dockerfile:120`).

Neon free (100 CU-hours/month, account-wide) has run out twice because an always-on Ecto pool kept the compute awake (`../lessons.md`, 2026-09-27 and 2026-10-20).

The owner wants to rewrite the app in **Effect TypeScript** on **Cloudflare Workers**, with these constraints:
- Stay on free tiers wherever possible.
- **Keep Neon and all existing data.**
- **Keep identical functionality.**

Cloudflare already fronts the domain (WAF, Turnstile, rate-limit rule).

Supporting documents:
- Research, with primary-source citations: `docs/research/2026-12-07-cloudflare-effect-port.md`.
- Behaviour checklist: `docs/research/2026-12-07-port-parity-inventory.md`.

## Relevant code (`main` @ `c9a6ed1`)

| Area | Files |
|---|---|
| Scheduling (the hard part) | `lib/music_studio/scheduling.ex`, `scheduling/{availability,recurrence,ics,notifier,google_calendar,google_auth,credentials}.ex`, config in `config/config.exs:108–132` |
| Booking UI | `lib/music_studio_web/live/{booking_live,booking_manage_live}.ex` |
| Home + inquiry | `lib/music_studio_web/live/home_live.ex`, `lib/music_studio/leads*` |
| Billing | `lib/music_studio/billing*`, `lib/music_studio_web/live/invoice_pay_live.ex`, `controllers/stripe_webhook_controller.ex` |
| Form guard | `lib/music_studio_web/form_guard.ex`, `lib/music_studio/{rate_limit,turnstile}.ex` |
| Edge/security | `lib/music_studio_web/plugs/{health,origin_guard,scanner_block,admin_auth}.ex`, `lib/music_studio/log_redactor.ex` |
| Schema | `priv/repo/migrations/*`, the `lessons_no_overlap` exclusion constraint (`20260901120000`), `priv/repo/seeds.exs` |
| Styles | `assets/css/app.css` (Tailwind v4 + daisyUI + `ms-*` tokens), theme toggle in `layouts/root.html.heex` |
| Behaviour spec | `test/**` (166 tests, 1 StreamData property), `e2e/specs/*.spec.ts` (Bombadil) |

## Design decisions

### Owner decisions (2026-12-07)

1. **Beacon CMS becomes content in code.** Published pages become TS/Markdown templates in the repo. There will be no admin UI and no `/cms`. Editing content means making a commit.
2. **Code home.** The TS app lives in `worker/` on this branch, next to the Elixir app. The Elixir app stays deployable until cutover.
3. **Tickets.** One Fizzy phase card, plus one GitHub issue per task on `tchalcraft/music_studio`.

### Platform

4. **One Worker with Static Assets.** CSS, JS, fonts and images are served as static assets, which are free and unlimited. Every dynamic route goes through one Effect `HttpRouter`, built **at module scope**, served through `HttpRouter.toWebHandler`, and run on a sync scheduler. Bindings and secrets come from `cloudflare:workers` `env`. The spike pins the Effect major version, with v4 (4.2.x) preferred.
5. **Database:**
   - The existing Neon schema and data stay exactly as they are. There is no data migration and the ORM is not swapped.
   - Every table is modelled with Effect `Schema`.
   - The SQL client is chosen in the spike:
     - **Default:** `@neondatabase/serverless` over HTTP (a single query per call, with `transaction()` for batched writes). Nothing stays connected between requests, which is the safest option for scale-to-zero.
     - **Alternative:** Hyperdrive (cache disabled) with `pg`. Choose it only if the spike shows Neon still suspends while Hyperdrive's 10-minute idle pool is open.
6. **Migrations:** new migrations are plain SQL files. Their runner records versions in Ecto's existing `schema_migrations(version bigint, inserted_at)` table. Both apps can then share one DB during cutover, and rolling back to Render stays possible. The runner runs from CI or locally, **never at request time**.
7. **UI:**
   - Pages are server-rendered HTML from the Worker.
   - **HTMX** handles live validation and fragment swaps: the slot grid, series preview, start/end steppers and form errors.
   - A short-lived signed cookie replaces LiveView flash.
   - The same `assets/css/app.css` is built with the npm `@tailwindcss/cli` plus daisyUI, so the site looks the same.
   - The Turnstile widget and the theme toggle (`localStorage` key `phx:theme`) are kept.
8. **Time:**
   - Scheduling is ported as pure TS functions.
   - The America/Vancouver offset is computed **for each date**, through `Intl`/Effect `DateTime`.
   - DST resolution matches Elixir: an ambiguous time takes the earlier instant, and a time in a gap takes the later one.
   - The spike verifies `Intl` time-zone support in workerd.

### Free-tier constraints that force changes

9. **Side-effect fan-out moves to a Cloudflare Queue.**
   - **Why:** Workers Free allows 50 subrequests and 10 ms of CPU per request. A weekly series to June 30 makes about 30 Google inserts, plus emails, Turnstile and DB calls.
   - **The request does:** the DB writes (one transaction, unchanged semantics), and enqueues one message per Google event or email.
   - **The consumer does:** mints and caches the Google token once per batch, writes `lessons.google_event_id`, and sends Resend mail. Failed messages retry, and messages that keep failing go to a dead-letter queue.
   - **What stays the same:** side effects remain best-effort and never fail the user's action.
   - **Observable change:** emails and calendar events can arrive seconds later than they do today.
10. **Crypto uses WebCrypto:** RS256 for the Google service-account JWT (PKCS#8 import), and HMAC-SHA256 for the Stripe signature. No pure-JS crypto libraries.
11. **Form guard:**
    - **Rate limit:** 5/hour per IP per form, keyed `"form:ip"`, with the IP from `cf-connecting-ip`. It is stored in a small Postgres table (`form_rate_limits`) behind a new migration. Free WAF rate limiting can only do one 10 s rule, and the submit writes to Neon anyway, so the table adds no Neon wake-ups.
    - **Turnstile:** still runs after the rate limit and **still fails open**, as today.

### Edge and security

12. The Worker becomes the origin:
    - **Retired:** OriginGuard and the `x-origin-auth` transform rule. Delete the rule at cutover.
    - **Kept in the Worker:** ScannerBlock paths (404) as defence in depth.
    - **Kept as is:** the WAF rules.
    - **Kept:** `GET`/`HEAD /up` (no DB access).
    - **Kept:** manage-token redaction in every log line (`console`/Workers Logs).
    - **Not ported:** AdminAuth, because the admin is gone.

### Parity rule

13. **Port behaviour as is, including the known gaps** listed in the inventory's §7:
    - no server-side slot validation
    - void invoices are payable
    - pause means 4 lessons
    - copy that disagrees with the code
    - the instrument is ignored in availability
    - non-deterministic teacher pick
    - reschedule mail has no ICS

    Each gap gets its own GitHub issue and is fixed separately from the port. Only Workers-forced changes (decisions 9–12) are allowed to differ, and each is listed here.

## Deliverables

- **① Spike (gate):** throwaway code in `worker/spike/`, plus a results note in `docs/research/`.
- **② `worker/` scaffold:** wrangler config (`nodejs_compat`, Static Assets, Queue and DLQ bindings), TS strict, Effect, `@cloudflare/vitest-pool-workers`, the Tailwind CLI build, and a CI job next to `mix precommit`.
- **③ Domain modules:**
  - `worker/src/db/*`: Schemas and the SQL service.
  - `worker/src/scheduling/*`: availability, recurrence, preview, ICS, tokens.
  - `worker/src/{leads,billing,catalog,teaching,analytics}/*`.
- **④ Routes:** `/`, `/book`, `/book/manage/:token`, `/invoices/:id/{pay,success,cancel}`, `POST /webhooks/stripe`, `/up`, static content pages, `robots.txt`, `sitemap.xml`, and 404.
- **⑤ Queue consumer:** Google Calendar and Resend.
- **⑥ Content export:** a read-only script that dumps the published Beacon pages from prod into `worker/content/`.
- **⑦ Cutover runbook:**
  - Deploy a preview on `workers.dev` against a Neon branch.
  - Route the domain to the Worker.
  - Keep Render suspended for 30 days as the rollback.
  - Update `CHANGELOG.md` and `docs/runbook.md`.

## Testing

- **Golden parity fixtures:**
  - A Mix task dumps the outputs of Elixir `Availability.compute`, `list_available_slots`, `preview_series`, `Recurrence` and `ICS` for a fixed set of inputs. The inputs cross both 2027 DST transitions, a June 30 boundary, and held/booked/buffer cases.
  - The TS tests assert byte-equal output.
- **Property:** port `availability_property_test.exs` to fast-check. Add a DST property: every slot's local time falls in [14:00, 21:00 − duration].
- **Ported example tests:** the files listed in the inventory's §6, rewritten in vitest-pool-workers against a local Postgres (CI service, as today). `booking_db_test` keeps the exclusion-constraint check against a real DB.
- **Stripe:** signed webhook fixtures cover a valid signature, a bad signature, a replay older than 300 s, multiple `v1` values, idempotent re-delivery, and the 200/500 semantics.
- **E2E:** fix the Bombadil selectors, then run the suite against the preview URL.
- **Manual:** on a Neon branch, run every flow: inquiry, single booking (ICS email received), series, skip/pause/cancel/reschedule, and a Stripe test-mode payment.
- **Free-tier checks:**
  - CPU ms per route from `wrangler tail`. Median must be under 10 ms.
  - Subrequests per route must be under 50.
  - Neon CU-hours over a week on preview, compared with today's ~3.5/day.

## Out of scope / deferred

- Fixing the parity gaps (separate issues).
- A CMS or admin UI.
- Moving off Neon (D1 etc.).
- Stripe Tax.
- Dropping Beacon tables and retiring the Elixir app (Task 16, after a 30-day rollback window).
- Workers Paid. It becomes the fallback only if the spike's kill criteria trip and the owner accepts $5/month.
