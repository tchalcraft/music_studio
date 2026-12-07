# Cloudflare Migrate (Effect TypeScript on Cloudflare Workers): implementation plan

> **ON HOLD (2026-12-07):** prod moved to Render Starter ($7/mo). This plan is parked; Fizzy #42 and GitHub #26–#42 carry the `on-hold` label.

> **For agentic workers:** this plan implements `docs/superpowers/specs/2026-12-07-cloudflare-effect-port-design.md`.
> The behaviour checklist is `docs/research/2026-12-07-port-parity-inventory.md`, and the platform facts are in `docs/research/2026-12-07-cloudflare-effect-port.md`.
> **Do not start Task 1+ until Task 0's kill criteria pass and the owner signs off.**
> Tasks 3–13 can run in parallel `wt` worktrees once Tasks 1–2 land.

**Goal:** Serve tristanchalcraftmusic.com from one Cloudflare Worker written in Effect TypeScript. Behaviour stays identical to the Phoenix app, the Neon database is the same one, and every service stays on its free tier.

**Architecture:**
- One Worker with Static Assets, serving an Effect `HttpRouter` through `toWebHandler`.
- Pages are server-rendered HTML, with HTMX for interactivity.
- Neon is reached per request: over HTTP by default, with Hyperdrive as the alternative.
- Side effects (Google Calendar, Resend) fan out through a Cloudflare Queue.
- The existing schema is used as-is. New migrations record their versions in Ecto's `schema_migrations` table.

**Tech Stack:** TypeScript (strict), Effect (version pinned by the spike), wrangler, `@neondatabase/serverless` or `pg` via Hyperdrive, HTMX, Tailwind v4 CLI + daisyUI, vitest + `@cloudflare/vitest-pool-workers`, fast-check, Bombadil.

## Global constraints

**Platform and cost:**
- Stay on free tiers: Workers Free, Neon Free, Resend free, Turnstile.
- Any change that would need a paid plan goes to the owner first.

**Behaviour:**
- Match the current app exactly. Known gaps are ported as they are, and each has its own issue.
- Spec decisions 9–12 list the only allowed deviations.

**Database:**
- No destructive DB changes.
- Beacon tables stay untouched until Task 16.
- Production is read-only for every task except cutover.

**Build and deploy:**
- Every route stays under a 10 ms median CPU and under 50 subrequests.
- The migration runner never runs inside a request.
- Secrets live only in wrangler secrets and GitHub Actions secrets, never in files.
- The Elixir app on `main` stays deployable throughout. `mix precommit` stays green.
- Each PR updates the `Unreleased` section of `CHANGELOG.md`. Commits follow `AGENTS.md`.

---

### Task 0 (#26): Spike — platform gate (about 2 days)
**Files:** `worker/spike/*` (throwaway), plus a new results note `docs/research/2026-12-07-spike-results.md`.
- **Effect on Workers:** a minimal Effect `HttpRouter.toWebHandler` Worker deployed to `workers.dev`, with a module-scope handler and the sync scheduler.
- **DB drivers:** run one real availability-sized query (lessons plus enrollments in a 62-day window) against a **Neon branch**. Do it twice: over Neon HTTP, and over Hyperdrive (no-cache) + `pg`. Record CPU ms (`wrangler tail`), wall time and bundle size for each.
- **Neon suspend:** leave each driver idle for 15 minutes and poll the Neon API compute state. Does it suspend within 5 minutes?
- **Time zones:** check that `Intl.DateTimeFormat` with `America/Vancouver` returns correct offsets on both sides of 2027-03-14 and 2027-11-07, locally and deployed.
- **Integrations:**
  - A Resend send with a `text/calendar` attachment opens as an invite in Gmail.
  - A WebCrypto RS256 JWT is exchanged for a Google token.
  - A Queue producer and consumer work on the Free plan.
- **Kill criteria:** the gate fails if any of these is true. Then the owner decides between Workers Paid ($5/month) and stopping.
  - Median CPU is over 10 ms on the query route.
  - Neon fails to suspend with both drivers.
  - `Intl` time zones are wrong.
  - Queues are unavailable on Free.

### Task 1 (#27): Scaffold `worker/`
**Files:** `worker/{package.json,tsconfig.json,wrangler.jsonc,vitest.config.ts,src/index.ts}`, `.github/workflows/worker.yml`, `.gitignore`.
- Set the compatibility date, `nodejs_compat`, the Static Assets directory, and the Queue + DLQ bindings.
- The build runs `@tailwindcss/cli` over a copy of `assets/css/app.css` and copies fonts and images.
- CI runs typecheck, lint and test against a Postgres 16 service, like today's CI.

### Task 2 (#28): DB layer + migration runner
**Files:** `worker/src/db/{client,schema/*.ts}`, `worker/migrations/*.sql`, `worker/scripts/migrate.ts`.
- Write an Effect `Schema` for every table and view in the inventory's §4.
- Add an `Sql` service layer, using whichever driver the spike picked.
- The runner reads and writes Ecto's `schema_migrations` table.
- First new migration: `form_rate_limits`.
- Test that a CI database created by `mix ecto.migrate` and the TS schemas agree on column names and types.

### Task 3 (#29): Catalog and Teaching reads, seeds parity
**Files:** `worker/src/{catalog,teaching}/*`.
- Port `list_instruments`, the active offerings, the student upsert by case-insensitive email, and the name split.
- Soft-deleted rows are excluded.

### Task 4 (#30): Scheduling core
**Files:** `worker/src/scheduling/{availability,recurrence,preview,tokens,time}.ts`, `lib/mix/tasks/parity.dump.ex` (Elixir fixture dumper), `worker/test/fixtures/scheduling/*.json`.
- Port `Availability.compute`: blocks for each date, the UTC-epoch grid, the buffer, minimum notice, half-open overlap, and sort plus dedup.
- Port `held_intervals`, `Recurrence`, the June 30 term end, and `preview_series`.
- Tokens are 24 bytes from `crypto.getRandomValues`, encoded base64url with no padding.
- Golden fixtures cross both DST transitions and the June 30 boundary.
- Port the property test to fast-check and add the DST property.

### Task 5 (#31): Home page and inquiry form
**Files:** `worker/src/routes/home.ts`, `worker/src/leads/*`, `worker/src/views/{layout,home}.ts`.
- Port the hero, about and rates sections and the inquiry form.
- Validation matches the Lead changeset: trim, downcase, the email regex, name ≤100 characters, message ≤2000.
- The `lead_created` event and the studio email are enqueued.
- The confirmation copy is identical.

### Task 6 (#32): Form guard
**Files:** `worker/src/guard/{rate_limit,turnstile}.ts`.
- 5/hour per IP per form, stored in Postgres, with the IP from `cf-connecting-ip`.
- Turnstile siteverify has a 5 s timeout and fails open. It is disabled when the secret is blank.
- Port `form_guard_test`.

### Task 7 (#33): Booking flow
**Files:** `worker/src/routes/book.ts`, `worker/src/views/book/*`.
- Steps: Lesson → Schedule → Details → Confirmed.
- **Single booking:** a 62-day month grid.
- **Series booking:** weekly or biweekly, weekday and time, start stepper, "School year" or "Pick your dates" end, live preview.
- **Writes:** `create_booking` and `create_series` (one transaction), mapping the exclusion-constraint error to `slot_taken`.
- The flash copy is identical.

### Task 8 (#34): Manage page
**Files:** `worker/src/routes/manage.ts`, `worker/src/views/manage/*`.
- Resolve the token to a series or a lesson.
- **Series:** list, skip (email), pause (4 lessons), cancel series.
- **Single lesson:** cancel (email) and reschedule (21-day slot list, email).
- Show "Booking not found." for an unknown token.

### Task 9 (#35): Emails and ICS
**Files:** `worker/src/email/{templates,ics,resend}.ts`, `worker/src/queue/consumer.ts`.
- Port the `EmailTemplate` HTML and text bodies, the subjects, From/Reply-To, and the ICS output byte-for-byte. The ICS uses CRLF, escaping, and `METHOD:REQUEST`.
- Golden tests run against Elixir `ics_test` and `email_template_test` output.

### Task 10 (#36): Google Calendar sync
**Files:** `worker/src/google/{auth,calendar}.ts`, the consumer handlers.
- WebCrypto RS256 JWT, with the token cached for each consumer batch.
- Insert, update and delete events with `sendUpdates=none`. Store `lessons.google_event_id`.
- A delete that returns 410 counts as success.
- The reschedule summary and description match the current behaviour.

### Task 11 (#37): Billing
**Files:** `worker/src/billing/*`, `worker/src/routes/{invoices,stripe_webhook}.ts`.
- Pay page, plus a Stripe Checkout session (`mode=payment`, one line item).
- **Webhook:**
  - Signature: HMAC over the raw body, 300 s tolerance, multiple `v1` values accepted.
  - Fulfilment: one transaction, idempotent on the session id.
  - Responses: 400 for a bad signature, 200 for a permanent error, 500 for a transient error.
- Port `stripe_webhook_controller_test`.

### Task 12 (#38): Content in code
**Files:** `worker/scripts/export-beacon.ts`, `worker/content/*`, `worker/src/routes/pages.ts`.
- Do a **read-only** export of the published Beacon pages and layouts from prod.
- Render them as TS/Markdown templates.
- Ship `robots.txt` with the current contents, `sitemap.xml` covering the real pages, and a 404 page.

### Task 13 (#39): Edge and security parity
**Files:** `worker/src/middleware/{scanner_block,redact,headers,health}.ts`.
- Scanner paths return 404, and `/up` is served before anything else.
- Manage tokens are redacted from logs.
- Add security headers.
- Review the WAF rules for the new origin, and plan removal of the `x-origin-auth` transform rule.

### Task 14 (#40): E2E
**Files:** `e2e/specs/*.spec.ts`, `.github/workflows/bombadil.yml`.
- Fix the stale selectors: `button[phx-click="next"]` and the "No open times" regex.
- Make the target URL a parameter, then run against the `workers.dev` preview.

### Task 15 (#41): Cutover and rollback
**Files:** `docs/runbook.md`, `CHANGELOG.md`, `../checkpoint.md`.
- Run the preview against a Neon branch for a week of CU-hour measurement.
- Then do the owner-run cutover:
  1. Snapshot the prod DB (Neon branch).
  2. Run the TS migrations.
  3. Route the domain to the Worker.
  4. Remove the transform rule.
  5. Suspend Render.
- Write a rollback checklist: re-point to Render and resume the service.

### Task 16 (#42): Decommission (deferred, after a 30-day rollback window)
- Drop the Beacon tables with a migration.
- Archive the Elixir app.
- Remove `render.yaml` and the Dockerfile.
