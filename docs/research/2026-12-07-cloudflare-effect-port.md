# Research: porting music_studio to Effect on Cloudflare Workers (free tier)

- **Date:** 2026-12-07
- **Question:** What would it take to run music_studio (Phoenix 1.7 + LiveView + Beacon on Render free) as Effect TypeScript on Cloudflare free, keeping Neon and identical behaviour?
- **Method:** primary sources only (official docs, pricing pages, source repos). Every claim cites its source. Anything not confirmed from a primary source is marked **unverified**.
- **Companion doc:** [`2026-12-07-port-parity-inventory.md`](2026-12-07-port-parity-inventory.md) lists what the app does today. The design is in [`../superpowers/specs/2026-12-07-cloudflare-effect-port-design.md`](../superpowers/specs/2026-12-07-cloudflare-effect-port-design.md).

## Premise corrections

- **Effect is at v4.** The npm `effect` package is 4.2.1 on the GitHub releases page ([releases](https://github.com/Effect-TS/effect/releases)), and the v4 docs are live ([v4 HttpRouter](https://effect.website/docs/v4/api/effect/http/HttpRouter)). The v3 DateTime page says "You're viewing v3, a previous version" ([v3 datetime](https://effect.website/docs/data-types/datetime/)). Pick v4 deliberately or pin v3; the spike decides.
- **Cloudflare free is tighter than assumed in three places:** the CPU budget, WAF rate limiting, and sending email to arbitrary recipients.

## 1. Cloudflare Workers free plan

- **Limits:** source is [workers/platform/limits](https://developers.cloudflare.com/workers/platform/limits/).
  - 100,000 requests/day, resetting at 00:00 UTC. Error 1027 when exceeded, with fail-open or fail-closed configurable.
  - **10 ms of CPU per HTTP request.**
  - **50 subrequests per request.**
  - 6 simultaneous outgoing connections.
  - Worker size 64 MiB uncompressed. 100 Workers per account. 5 Cron Triggers per account. 64 env vars.
  - Startup 1 s. Memory 128 MB.
- **Free allowances:** source is [workers/platform/pricing](https://developers.cloudflare.com/workers/platform/pricing/).
  - D1: 5M rows read, 100k rows written, 5 GB.
  - KV: 100k reads/day, 1k writes/day.
  - Durable Objects: 100k requests/day, SQLite backend only.
  - R2: 10 GB-month.
  - Queues: 10k operations/day.
  - Hyperdrive: 100k queries/day.
- **Durable Objects on Free:** "Workers Free plan can only create and access SQLite-backed Durable Objects" ([durable-objects/platform/pricing](https://developers.cloudflare.com/durable-objects/platform/pricing/)).
- **Static Assets:**
  - 20,000 files per version and 25 MiB per file ([limits](https://developers.cloudflare.com/workers/platform/limits/)).
  - "Requests to static assets are free and unlimited." Requests that invoke the Worker are billed as Worker requests ([static-assets billing](https://developers.cloudflare.com/workers/static-assets/billing-and-limitations/)).
- **Cold starts:**
  - Isolates "eliminate the cold starts of the virtual machine model". Cloudflare gives no millisecond figure.
  - Isolates may be evicted, so don't rely on global mutable state ([how-workers-works](https://developers.cloudflare.com/workers/reference/how-workers-works/)).
- **`Intl` / time zones:** the web-standards page doesn't list `Intl` time-zone data ([web-standards](https://developers.cloudflare.com/workers/runtime-apis/web-standards/)). **Unverified.** Test `Intl.DateTimeFormat({timeZone: "America/Vancouver"})` in `wrangler dev` and when deployed.
- **Turnstile:** free, up to 20 widgets, unlimited challenges ([turnstile/plans](https://developers.cloudflare.com/turnstile/plans/)).

## 2. Connecting to Neon

- **Hyperdrive on Free:** source is [hyperdrive limits](https://developers.cloudflare.com/hyperdrive/platform/limits/).
  - 10 configs, about 20 origin connections.
  - 10-minute idle timeout, 60 s statement limit.
  - The documented driver is `pg` with `nodejs_compat` ([hyperdrive get-started](https://developers.cloudflare.com/hyperdrive/get-started/)).
  - Hyperdrive "does not invalidate cached read results" after writes. **Booking reads need a no-cache config.**
- **`nodejs_compat`:** needed before compatibility date 2026-08-04, which turns it on by default. `net` is supported; `tls` is partial ([runtime-apis/nodejs](https://developers.cloudflare.com/workers/runtime-apis/nodejs/)).
- **TCP `connect()`:** must be called inside a handler, not at global scope. Port 25 is blocked ([tcp-sockets](https://developers.cloudflare.com/workers/runtime-apis/tcp-sockets/)).
- **Neon serverless driver:**
  - HTTP is the default for single queries. WebSocket `Pool`/`Client` exist for transactions.
  - "WebSocket connections can't outlive a single request" on edge runtimes ([serverless-driver](https://neon.com/docs/serverless/serverless-driver)).
  - Neon's Cloudflare guide uses Hyperdrive with a client created inside `fetch` and closed per request ([guides/cloudflare-workers](https://neon.com/docs/guides/cloudflare-workers)).
- **Neon Free plan:** sources are [plans](https://neon.com/docs/introduction/plans) and [auto-suspend](https://neon.com/docs/introduction/auto-suspend).
  - 100 CU-hours/month, described as "enough to run a 0.25 CU compute… for 400 hours/month".
  - Scale-to-zero fixed at 5 minutes.
  - 1 GB storage per project, 20 GB total. 100 projects. 10 branches per project.
  - A suspended compute accrues no CU-hours.
- **Autosuspend and connection style:** Neon doesn't define what activity keeps compute awake. The only explicit exception it names is a logical-replication subscriber ([scale-to-zero-guide](https://neon.com/docs/guides/scale-to-zero-guide)). **Unverified:** Hyperdrive's 10-minute idle pool could hold Neon awake past its 5-minute window. Measure compute state in the spike.
- **Expected effect on burn:** if connections are per-request and traffic is bursty, CU-hours should drop. The old always-on Ecto pool kept a 0.25 CU compute awake around the clock, about 182 CU-hours/month, which is over the cap.

## 3. Effect on Workers

- **`HttpRouter.toWebHandler`:** in v4 it returns `handler(Request) => Promise<Response>` plus `dispose` ([v4 HttpRouter](https://effect.website/docs/v4/api/effect/http/HttpRouter)).
  - Cloudflare guidance: build the handler at module scope, use `new Scheduler.MixedScheduler("sync")`, don't start fibers inside `fetch`, and read bindings from `cloudflare:workers` `env`.
  - There is no `@effect/platform-workers` package.
- **SQL:** `@effect/sql-pg` has `PgMigrator`, which tracks migrations in a table. Schema dumps need `pg_dump`, which can't run on Workers ([PgMigrator](https://effect.website/docs/v4/api/sql-pg/PgMigrator)). **Unverified:** whether `@effect/sql-pg` works over Hyperdrive on Workers.
- **DateTime:** v3 handles IANA zones (`makeZoned` returns `Option`, DST built in) ([datetime](https://effect.website/docs/data-types/datetime/)). It doesn't say whether it depends on `Intl`. **Unverified in workerd.**
- **Not verified:** bundle size against the 64 MiB limit and the 10 ms CPU budget. Measure in the spike.

## 4. Replacing LiveView

Durable Objects WebSockets are on Free (SQLite backend; use hibernation) ([DO pricing](https://developers.cloudflare.com/durable-objects/platform/pricing/)), but the booking flow doesn't need them. It is "fetch slots when the date changes" plus one POST to confirm. **Recommendation:** server-rendered HTML from the Worker, with a small HTMX/vanilla fragment swap for the slot grid.

## 5. Replacing Beacon CMS

Payload's supported Postgres adapter is Drizzle-based, and its docs don't mention Workers or Neon ([payload database](https://payloadcms.com/docs/database/overview)). Payload on Workers is **unverified** and probably too heavy. **Owner decision (2026-12-07): content in code.** Pages become TS/Markdown in the repo, with no admin UI.

## 6. Email

- **Cloudflare Email Sending on Free** only delivers to verified destination addresses ([email-service](https://developers.cloudflare.com/email-service/), [send-email-workers](https://developers.cloudflare.com/email-routing/email-workers/send-email-workers/)).
- **Resend:**
  - `POST https://api.resend.com/emails` with `Authorization: Bearer`.
  - Attachments are `content` (buffer or Base64) plus `filename`, up to 40 MB after Base64 ([send-email](https://resend.com/docs/api-reference/emails/send-email)).
  - The Workers guide uses the Node SDK ([send-with-cloudflare-workers](https://resend.com/docs/send-with-cloudflare-workers)). Plain `fetch` should work but is **unverified**.
  - One send is one subrequest.
- **ICS:** a `text/calendar` attachment through Resend `attachments`. Verify with a real invite.

## 7. Rate limiting

- **WAF rate limiting on Free:** one rule, 10 s period only, IP characteristic only, no custom counting expression ([waf/rate-limiting-rules](https://developers.cloudflare.com/waf/rate-limiting-rules/)).
- **Workers Rate Limiting binding:** 10 s or 60 s periods, approximate, counted per location ([rate-limit binding](https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/)). Whether it's on the free plan is **unverified**. It also can't express "5 per hour".

## 8. Migrations

- **Keep the Ecto-created schema as is.** Snapshot it first with `pg_dump --schema-only`, a data dump, or a Neon branch.
- **Drizzle option:** `drizzle-kit pull` introspects the schema into TypeScript ([drizzle migrations](https://orm.drizzle.team/docs/migrations)). Baselining an existing database isn't documented, so **unverified**.
- **Alternative:** a small SQL runner that records versions in Ecto's own `schema_migrations` table, so both apps see the same history.

## 9. Free-tier risks

- **10 ms CPU:** only CPU counts, not I/O waits. Effect runtime work, HTML rendering, and pure-JS crypto do count. Use WebCrypto for RS256 (Google JWT) and HMAC (Stripe). **Unverified against real timings.**
- **50 subrequests:**
  - Resend, Turnstile, Google and Neon HTTP calls each count.
  - **A weekly series runs to June 30, so from December that's about 30 lessons. Each lesson is one Google insert, so the series exceeds 50.** The fan-out has to move to a Queue consumer, and the Google token should be cached.
- **100k requests/day:** fine for a studio site.

## Recommended stack on Cloudflare free

- **App:** one Worker running Effect `HttpRouter.toWebHandler`, built at module scope with a sync scheduler. It renders HTML server-side, and Static Assets serve JS/CSS/images.
- **Database:**
  - Default: Neon HTTP driver, one connection per request.
  - Alternative: Hyperdrive (no-cache) + `pg`.
  - The spike picks one based on CPU and whether Neon suspends.
- **Edge:** Turnstile, the single WAF rate-limit rule, and an app-level 5/hour limit stored in Postgres.
- **Email:** Resend.
- **Side effects:** Cloudflare Queue for Google Calendar and email fan-out.
- **Content:** in code, with no CMS.

## Blockers / paid-tier triggers

- **Workers Paid ($5/month):** needed if real SSR + DB exceeds 10 ms CPU, or if the Queue workaround for 50 subrequests proves unworkable.
- **Neon Free:** a compute that never sleeps blows the cap. Measure the idle behaviour.
- **Effect on Workers:** no official adapter package. Bundle size and SQL-client compatibility are unverified.
- **`Intl` time zones in workerd:** unverified.

## Go / no-go

**Go, gated by a time-boxed spike (~2 days).** Verify:
1. `toWebHandler` + DB driver + a real availability query, measured against 10 ms CPU.
2. Neon compute state while idle.
3. `Intl` America/Vancouver in workerd.
4. A Resend send with an ICS attachment.
5. WebCrypto RS256.
6. Queues on Free.

If CPU or Neon sleep fails, the $5 Workers plan is the cheapest fallback, and it still removes the cold start.
