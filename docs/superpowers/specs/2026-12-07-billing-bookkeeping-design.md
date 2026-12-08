# Billing and month-end bookkeeping

_2026-12-07_

> **Database (done 2026-12-08 22:33 UTC):** production moved from Neon to **Supabase Free**:
> Postgres 17, `us-west-2` (Oregon, next to Render), the Supavisor session pooler on port
> 5432 (IPv4), and TLS trust from the OS store plus `priv/certs/supabase-prod-ca-2021.crt`.
> The Data API is off, and `anon`/`authenticated` have no grants on `public`, including
> default privileges. That means new Oban and billing tables get no API grants either.
> Neon stays idle as the rollback copy. Migration plan:
> `Tristan/docs/superpowers/plans/2026-12-07-neon-to-supabase.md`.
>
> **Hard gate: backups before billing data.** Supabase Free has **no backups**. The nightly
> encrypted `pg_dump` to R2 from the migration plan must be running **before any billing
> data lands in prod**, so before Phase 2 is deployed. It is waiting on an `age` key from
> the owner. Phase 1 adds only empty tables and can ship first.
>
> **Amendments (2026-12-08, owner review):**
> 1. **Stripe is mocked.** The account isn't activated, and prod runs test keys with no
>    webhook secret. A `PaymentProvider` seam has a Fake provider (dev/test only) that runs
>    the real `Checkout.fulfill_session/1`. Prod hides card payment until
>    `CARD_PAYMENTS_ENABLED=true`. Stripe go-live (Phase 7) waits for the owner to activate
>    the account.
> 2. **Receipts are not emailed by default.** Each account has a `statement_delivery`
>    preference: `on_request` (default), `per_lesson`, `monthly` or `yearly`. The teacher can
>    also send a statement ad hoc for any date window. Invoices are still emailed when
>    issued.
> 3. **The webhook inbox moves from Phase 1 to Phase 7,** where it is first used.

## Context

The studio bills families **monthly in arrears**. Families pay by Interac e-transfer, cash,
or card through Stripe.

The `Billing` context has `Invoice`, `InvoiceLineItem` and `Payment`, and `Payment.method`
already lists `cash`, `e_transfer` and `stripe`. But nothing in production does any of
the following:
- creates an invoice or records a manual payment;
- marks a lesson `completed`;
- runs a scheduled job;
- gives the teacher a billing screen.

The Stripe path (`invoice_pay_live.ex`, `checkout.ex`) has these gaps:
- It handles only `checkout.session.completed`.
- It charges `subtotal_cents`.
- It doesn't check `payment_status`, the invoice's status, the amount, the currency or
  `livemode`.

**Goal:**
- At month end, count the lessons actually given and draft one invoice per payer.
- The teacher reviews and issues the drafts.
- Track every payment whatever its method, and match e-transfers from Interac emails.
- Give customers receipts and statements on request, or on a delivery schedule they
  choose (after each lesson, monthly or yearly).
- Keep an immutable, exportable record for audits and the CRA.

## Decisions

| Topic | Decision |
|---|---|
| Billing model | Monthly in arrears. Invoice the lessons completed in the month. |
| Tax | Not GST-registered (small supplier). `tax_cents = 0`; the field is kept. Documents show no GST line. |
| Attendance | A nightly job sets past `scheduled` lessons to `completed`. The teacher flips exceptions in a month review screen. |
| What's billable | **Only `completed` lessons.** No-shows and cancellations are never billed. |
| Manual payments | Admin entry for cash and e-transfer, **plus** Interac email matching that only *suggests*. The teacher always confirms. |
| Email intake | **Resend Inbound** (Resend is already the email vendor). |
| Orchestrator | **Oban (OSS)** inside the app. |
| Customer documents | HTML email plus a tokenized printable page, which the customer can print or save as PDF. No server-side PDF. |
| Payment terms | Net 14 days (a setting). |
| Receipts and statements | Not emailed by default. A per-account `statement_delivery` preference sends them `per_lesson`, `monthly` or `yearly`, and the teacher can send any date window ad hoc. Invoices are emailed when issued. |
| Card payments | Mocked behind a provider seam until the Stripe account is activated. Prod shows e-transfer instructions instead. |
| Issuing | Manual. Drafts are generated automatically; the teacher reviews and issues them. |

### Why Resend Inbound rather than the Gmail API

The studio Gmail is a consumer account, so the Calendar service account can't read it.
The Gmail API would need an OAuth refresh token for the restricted `gmail.readonly` scope.
Tokens for an app in "Testing" mode expire after 7 days, and the token could read the
**whole inbox**.

With Resend:
1. A Gmail filter forwards only the Interac emails to a secret address on a subdomain
   whose MX record points to Resend.
2. Resend POSTs a Svix-signed `email.received` webhook.
3. The app fetches the email body from Resend's receiving API.

This exposes less and adds no new vendor.

### Why Oban

- Jobs are durable, with retries and uniqueness.
- Cron runs in `America/Vancouver`.
- A domain change and its follow-up job commit in **one transaction** (transactional
  outbox).
- No new infrastructure.

The alternatives are weaker:
- Quantum has no persistence, so a run missed during a deploy is lost.
- An external cron has weak retries and needs prod DB credentials in CI.

Each worker's `perform/1` calls exactly one context function. Workers stay thin, so if the
on-hold Cloudflare/Effect port resumes, only this shell needs replacing.

## Architecture

```mermaid
flowchart LR
  subgraph cron["Oban cron (America/Vancouver)"]
    ac[AutoCompleteLessons]
    md[MonthEndDrafts]
    mo[MarkOverdue]
    ex[MonthlyExport / AnnualExport]
  end
  ac --> teach[Teaching]
  md --> inv[Billing.Invoicing]
  mo --> led[Billing.Ledger]
  ex --> books[Books.Export]
  admin["/admin/* (AdminAuth)"] --> inv & led & acct[Billing.Accounts] & teach
  stripe([Stripe webhook]) --> wh[Webhooks inbox] --> led
  resend([Resend email.received]) --> wh --> inbound[Inbound: parse + match] -.suggest.-> admin
  inv & led --> docs[Billing.Documents / Notifier] --> cust(["/d/:token, /pay/:token, email"])
  inv & led & acct --> audit[(audit_events)]
```

**Contexts.** These are plain functions with no Oban dependency:
- `Billing.Accounts`: who pays.
- `Billing.Invoicing`: drafts, issuing, voiding, reissuing, numbering.
- `Billing.Ledger`: payments, allocations, refunds, balances, status.
- `Billing.Documents` and `Billing.Notifier`: invoices, receipts, statements.
- `Inbound`: Resend webhook, Interac parser, matcher.
- `Books.Export`: CSV export and archive.
- `Audit`: an append-only log, written as a required step, not best-effort.

**Shells:**
- Workers live in `lib/music_studio/workers/`.
- Admin LiveViews live under `/admin`, in `live_session :admin`. They use
  `on_mount: [OriginGuard, {AdminAuth, :require_admin}]`; `AdminAuth` now stores the
  actor's name.
- Customer pages are `/d/:token` and `/pay/:token`.

## Audit invariants

These apply to every phase:

1. **Issued invoices are immutable.**
   - A DB trigger blocks updates to non-draft invoices, except to `status`, `voided_*`
     and `updated_at`.
   - Line items on a non-draft invoice can only gain a `voided_at`.
   - Corrections are made by voiding and reissuing.
   - Rows that carry a number can't be deleted.
2. **Payments are never hard-deleted.** They are voided with a reason, and a
   `BEFORE DELETE` trigger raises.
3. **Every billing change writes an `audit_events` row** inside the same transaction,
   recording the actor, action, subject, changes and reason. A trigger rejects UPDATE and
   DELETE on that table.
4. **Numbers are near-gapless.**
   - Invoices: `INV-YYYY-NNNN`. Receipts: `R-YYYY-NNNN`.
   - Numbers come from a `document_sequences` counter row
     (`INSERT … ON CONFLICT DO UPDATE … RETURNING`), assigned at issue time inside the
     issuing transaction.
   - A rollback frees the number. Drafts have no number, and voided invoices keep theirs.
5. **A lesson is billed at most once.** A unique index on `invoice_line_items(lesson_id)`
   applies `WHERE lesson_id IS NOT NULL AND voided_at IS NULL`.
6. **Foreign keys use `restrict`.** `invoice_line_items.invoice_id` changes from
   `delete_all`, and `payments.invoice_id` changes from `nilify_all`.

## Phases

Each phase ships as its own PR in a `wt` worktree, built from small commits and tracked
by its own Fizzy card.

### 0. Read-only verification (no code)

**Stripe (checked 2026-12-08):** the account isn't activated (`charges_enabled`,
`payouts_enabled` and `details_submitted` are false). Prod runs `sk_test`/`pk_test`,
`STRIPE_WEBHOOK_SECRET` isn't set on Render, and no webhook endpoints exist. Repeat these
checks at go-live (Phase 7):
- Run `Stripe.health_check/0` in prod.
- Confirm `GET /v1/account` reports live mode, `charges_enabled` and `payouts_enabled`.
- Confirm `GET /v1/webhook_endpoints` lists our URL and events.
- Confirm `STRIPE_WEBHOOK_SECRET` is set on Render.
- Confirm Cloudflare doesn't challenge `POST /webhooks/*`.

**Resend:** check that the plan includes inbound, and note its quotas and how long
received mail is kept.

**Database:** the Supabase migration is complete. Confirm the nightly encrypted `pg_dump`
to R2 is running and that a restore from it works. This gates Phase 2 (see the note at
the top).

**Render:** on Starter (confirmed; `render.yaml` was updated in PR #53).

### 1. Foundations

**Dependencies:** `oban`. `nimble_csv` arrives with Phase 9.

**Migrations:**
- Oban's own migration, with the version pinned.
- `audit_events`.

**Oban config:**
- `notifier: Oban.Notifiers.PG` and `insert_trigger: false`. The PG notifier works inside
  a single node without any database LISTEN/NOTIFY. So it keeps working whether the app
  connects through Supavisor's session mode (5432) or transaction mode (6543). Oban's
  polling is free on Supabase, which has no compute meter, and it counts as the database
  activity that stops a Free project from pausing.
- Queues `default: 2` and `mailers: 1`. Oban's queues take connections from the Repo
  pool, and the pool stays at `POOL_SIZE` 5 (the app already holds about 10 Supabase
  connections with that setting). Size the queues so web requests still get connections.
- Pruner keeps 30 days. Lifeline is on. `shutdown_grace_period` is 20 s.
- `testing: :manual` in test.
- Cron is off in dev by default, so a dev server never sends real invoices or reminders.
  Dev still uses the Neon dev branch for now. CI and prod run Postgres 17.

**Supervision:** start Oban after `RateLimit` and before Beacon and Endpoint
(`application.ex`). Keep `POOL_SIZE` at 5. Raise it only after confirming that
Supavisor's session-mode connection cap fits two instances during an overlapping Render
deploy.

**Admin:** add the `/admin` shell. `AdminAuth` stores the username, and LiveViews get
`current_actor` set to `"admin:<user>"`.

**Payment-provider seam (Stripe mocked):**
- `Billing.PaymentProvider` behaviour, implemented by `Billing.Stripe` and
  `Billing.FakeProvider`. The Fake provider is compiled only when `:fake_payments` is set,
  which is dev and test only.
- The Fake checkout page `/fake-checkout/:token` uses a signed `Phoenix.Token`. "Simulate
  success" sends a Stripe-shaped session to `Checkout.fulfill_session/1`.
- `Billing.Payments.card_payments_enabled?/0` reads `CARD_PAYMENTS_ENABLED` in prod. When
  it's off, the pay page shows Interac e-Transfer instructions.

### 1b. Fulfillment guards (part of Phase 1)

- Only `open` and `overdue` invoices can be paid. Checkout charges `total_cents`. The
  **amount due** replaces it once the Phase 6 ledger exists.
- Require `payment_status == "paid"`, plus a `livemode` and currency that match.
- Deferred to Phase 7, which has the ledger and live Stripe:
  - an `Idempotency-Key`;
  - recording a payment against a void or paid invoice as unallocated credit, with an
    owner alert;
  - moving the analytics insert out of the payment transaction.

### 2. Payer identity

Two problems today:
- Nothing creates guardians.
- `upsert_student` matches on email alone, so siblings booked under one email collapse
  into a single student.

**Schema:**
- `billing_accounts` (`display_name`, `email`, `phone`, `guardian_id`, `notes`,
  `deleted_at`, `statement_delivery`), with a unique index on `lower(email)` among rows
  that aren't deleted. `statement_delivery` is an `Ecto.Enum` with values `on_request`
  (default), `per_lesson`, `monthly` and `yearly`. The teacher sets it on the account page
  when a client asks.
- `students.billing_account_id`.
- `billing_account_aliases` (`kind`, `value_normalized`), unique on both columns. These
  are learned from confirmed e-transfers.

**Behaviour:**
- **Payer of a lesson** = the lesson's student's `billing_account_id`.
- **Backfill:** an idempotent `Accounts.backfill!/0`, keyed on
  `lower(trim(student.email || latest enrollment.contact_email))`. Students with no email
  are reported as unassigned.
- **Booking:** calls `Accounts.ensure_for_student/2`, and students are now matched on
  email plus first name.

**Admin:** `/admin/accounts` lists accounts and unassigned students, and supports linking,
merging (audited) and aliases.

### 3. Attendance

- `Teaching.auto_complete_past_lessons/1` sets every `scheduled`, non-deleted lesson with
  `scheduled_end < now - 1h` to `completed`. It has no day filter, so missed runs catch up.
  It writes one audit row per run.
- `Teaching.set_attendance/3` allows `completed`, `no_show` and `cancelled`, plus
  `scheduled` for future lessons. It refuses lessons that are already billed.
- **Admin:** `/admin/lessons?month=YYYY-MM` shows the month grouped by account, with
  status toggles and a "billed" badge.
- **Index:** `lessons(status, scheduled_end) WHERE deleted_at IS NULL`.

### 4. Monthly invoicing

**Schema:**
- `invoices` gains `billing_account_id`, `period_start`, `period_end`, `number`,
  `issued_at`, `voided_at`, `void_reason`, `voided_by`, `replaces_invoice_id`, `notes`
  and `kind`.
- A CHECK enforces `total = subtotal + tax`.
- At most one live invoice per account per period: unique on
  `(billing_account_id, period_start)` where `status <> 'void'`.
- `invoice_line_items` gains `kind` (`lesson` or `adjustment`; only adjustments may be
  negative) and `voided_at`.
- New tables `document_sequences` and `billing_runs` (`period_start` unique, `status`,
  `summary`).

**`Invoicing.generate_drafts(period_start, actor)`:**
1. Takes `pg_advisory_xact_lock` on the period.
2. Collects billable lessons: `completed`, not deleted, not on an active line, and
   **starting before `period_end`**. There's no lower bound, so lessons flipped late
   roll into the next month.
3. Groups them by account. Lessons with no account become exceptions in the run summary.
4. Upserts a draft per account, replaces its `lesson` lines, keeps its `adjustment` lines,
   and recomputes the subtotal.
5. If an account's invoice for the period is already issued, the new lessons wait for
   next month.

**Other functions:**
- `issue/2` requires that every line is priced. It assigns the number, sets `due_on` to
  net 14, sets `status` to `open` (or `paid` if the total is zero), applies any account
  credit, and enqueues the invoice email in the same Multi.
- `void/3` frees the voided invoice's lessons and moves its allocations to account credit.
- `reissue/2` creates a new draft that points back via `replaces_invoice_id`.

**Workers:**
- `MonthEndDrafts` runs daily at 07:00 and catches up: if last month has no billing run,
  it drafts the invoices and emails the teacher a review link.
- `IssueReminder` runs daily at 09:00 and nudges when drafts are more than 3 days old.

**Admin:** `/admin/billing/:period`, `/admin/invoices`, `/admin/invoices/:id` (edit draft,
issue, void, reissue, resend).

### 5. Customer documents

**Tokens** live in `access_tokens` (`token_hash`, `subject_type`, `subject_id`,
`expires_at`, `revoked_at`, `last_used_at`):
- 32 random bytes, base64url-encoded. Only the sha256 is stored.
- A token is minted **inside the email worker** and is never stored in job args.
- Each resend mints a new token.
- Voiding an invoice revokes its tokens, and the page then points to the replacement.

**Why not the existing ID-based URLs:**
- UUIDv7 IDs are partly time-ordered, show up in logs, and can't be revoked.
- `Phoenix.Token` can't be revoked per document.

**Routes:**
- `/d/:token` is the printable invoice, receipt or statement. It uses `@media print`,
  `Cache-Control: private, no-store` and `X-Robots-Tag: noindex`.
- `/pay/:token` replaces `/invoices/:id/pay`.
- Stripe's success and cancel URLs carry no token.
- `LogRedactor` covers both paths.

**`Billing.Documents` and `Billing.Notifier`:**
- They reuse `Scheduling.studio_identity/0` and the `EmailTemplate` styling.
- Payment instructions include the e-transfer address and ask the payer to put the
  invoice number in the memo.
- Reply-To is the organizer.

**Statements.** One document, `statement(account, from, to)`, covers every cadence. It
lists the lessons given in the window, the invoices issued, the payments with their
receipt numbers, and the opening and closing balance.

**Delivery:**
- Invoices are emailed when issued (`SendInvoiceEmail`).
- Receipts and statements are emailed only:
  - by the account's `statement_delivery` preference;
  - by an ad hoc admin action, "Email statement…", with a `from`/`to` window and an
    optional recipient override;
  - by the per-payment "Email receipt" button.
- `StatementDelivery` (daily 08:00, catch-up) handles the preference:
  - `per_lesson`: one email covering lessons completed since the last send.
  - `monthly`: on or after the 1st, for the previous month.
  - `yearly`: on or after Jan 15, for the previous year.
- Sends are logged in `statement_deliveries` (`billing_account_id`, `cadence`,
  `period_start`, `period_end`, `sent_at`, `requested_by`), unique on
  `(billing_account_id, cadence, period_start)` for automatic cadences, so re-runs never
  double-send.

**Workers:** `SendInvoiceEmail` and `SendStatementEmail` (which also sends single
receipts), on the `mailers` queue, unique per subject and window.

### 6. Payments ledger

**Schema:**
- `payments` gains:
  - `billing_account_id`, `received_on`, `receipt_number` (unique), `recorded_by`
  - `voided_at`, `void_reason`, `voided_by`
  - `interac_reference`, unique where present
  - Stripe fields: `charge_id`, `balance_transaction_id`, `fee_cents`, `net_cents`,
    `livemode`
- A `BEFORE DELETE` trigger raises on `payments`.
- `payment_allocations` (`payment_id`, `invoice_id`, `amount_cents > 0`, `voided_at`).
- `refunds` (`payment_id`, `invoice_id` nullable, `amount_cents`, `method`, `reason`,
  `stripe_refund_id` unique, `fee_cents`, `refunded_at`, `recorded_by`).
- An `invoice_balances` view.

**Derivation:**
- `paid` = active allocations − refunds attributed to the invoice.
- `due` = `total − paid`.
- **Account credit** = active payments − active allocations − unattributed refunds. This
  is where overpayments sit.
- `Ledger.recompute_status/2` is a pure function: `void` → `paid` (`due <= 0`) →
  `overdue` (`due_on < today`) → `open`. It runs in every Multi that touches money.
- `MarkOverdue` runs at 02:30.

**Functions:**
- `record_payment/2` allocates to the oldest due invoice first, puts the remainder into
  credit and numbers the receipt. It does **not** email anything. The receipt is
  viewable, appears on statements, and is emailed only by preference or on request
  (Phase 5).
- `void_payment/3` refuses Stripe payments; those must be refunded instead.
- `refund/4` locks the payment row and caps the refund at what is still refundable.

**Admin:** `/admin/payments` and `/admin/payments/new` (cash or e-transfer, prefilled
from an invoice), plus a ledger on the account page.

### 7. Stripe go-live (deferred until the owner activates Stripe)

**Gate:**
- The owner completes Stripe onboarding so `charges_enabled` is true.
- Live keys go on Render.
- The webhook endpoint is registered.
- `STRIPE_WEBHOOK_SECRET` is set.
- Then flip `CARD_PAYMENTS_ENABLED=true`.

**Webhook inbox (moved here from Phase 1):** `webhook_events` (`provider`, `external_id`,
`type`, `payload`, `received_at`, `processed_at`, `attempts`, `last_error`), unique on
`(provider, external_id)`. `Webhooks.ingest/4` inserts the event and enqueues
`ProcessWorker` in a single `Ecto.Multi`. Phase 8 (Resend) reuses it.

**Webhook flow.** The webhook verifies the request, calls `Webhooks.ingest("stripe", evt_id, …)`
and returns 200. `ProcessWorker` then dispatches on the event type:

| Event | Handling |
|---|---|
| `checkout.session.completed`, `checkout.session.async_payment_succeeded` | `record_payment(:stripe)`, then `FetchStripeFees` |
| `charge.refunded`, `refund.created`, `refund.updated` | Upsert a refund keyed on `stripe_refund_id`, so refunds made in the dashboard reconcile |
| `charge.dispute.created` | Alert the owner |

**Other pieces:**
- `FetchStripeFees` reads `payment_intent` with `expand[]=latest_charge.balance_transaction`
  and records the fee and net amount, so the books reconcile gross against net. It snoozes
  if the data isn't ready yet.
- The admin refund button calls `POST /v1/refunds` with an idempotency key. The ledger row
  comes from the webhook.
- `Release.stripe_check/0` is a read-only prod check (account, livemode, flags, endpoints).

### 8. Interac intake (Resend Inbound)

**Setup:**
- A subdomain gets an MX record pointing to Resend.
- Env vars: `INBOUND_ADDRESS` (a secret local part), `RESEND_WEBHOOK_SECRET` and
  `INTERAC_ALLOWED_SENDERS`.
- A Gmail filter forwards the Interac emails. The admin inbox shows Gmail's
  forwarding-confirmation email so the teacher can complete setup.

**Schema:**
- `inbound_emails` (`provider_email_id` unique, `message_id`, `from`, `to`, `subject`,
  `received_at`, `payload` holding the full body and headers as evidence, `state`,
  `parser_version`, `error`).
- `etransfer_notices` (`inbound_email_id` unique, `amount_cents`, `sender_name`,
  `sender_email`, `memo`, `interac_reference` unique, `state`, `payment_id`,
  `decided_by`, `decided_at`).
- `etransfer_candidates` (`notice_id`, `invoice_id`, `score`, `reasons`, `rank`).

**Flow:**
1. `POST /webhooks/resend`:
   - `CacheBodyReader` also caches the raw body for this path.
   - `Inbound.Svix` verifies the signature: HMAC-SHA256 over `"#{id}.#{ts}.#{body}"`,
     keyed with the base64-decoded `whsec_` secret. The result is compared in constant time
     against each `v1,` signature, with 300 s tolerance.
   - The event then goes to `Webhooks.ingest("resend", svix_id, …)`.
2. `FetchInboundEmail` gets `/emails/receiving/:id` with Req, using the same `:req_plug`
   test pattern as Stripe.
3. `ParseAndMatch`:
   - **Sender gate.** `to` must be the secret address, and the original From must be on
     the allowlist. Otherwise the email is marked `rejected_sender`: kept, but never
     scored.
   - **`Inbound.InteracParser`** is a pure function with versioned templates. It never
     follows links. It extracts the amount, sender, memo and reference number, or returns
     `:unrecognized`.
   - **`Inbound.Matcher`** is a pure function that scores each candidate:

     | Signal | Score |
     |---|---|
     | Invoice number in the memo | +60 |
     | Amount equals the amount due | +50 |
     | Amount equals the total | +40 |
     | Amount equals the sum of the account's open invoices | +35 (split) |
     | Learned alias | +40 |
     | Fuzzy surname match | +25 |
     | Matching email | +30 |
     | Email arrived before the invoice was issued | −20 |

   - **Outcome:** `suggested` if the top score is ≥ 70 and leads by ≥ 20; otherwise
     `needs_review` if there are candidates, or `unmatched` if there are none.
   - **Nothing is ever auto-paid,** and there is no confirm link in any email.
4. **`/admin/etransfers`** lets the teacher confirm a notice. Confirming creates an
   `:e_transfer` payment with its allocations and learns the alias. The teacher can also
   reassign a notice, record it as credit or dismiss it. Raw unrecognized and rejected
   emails are shown too.
5. **`RescoreNotices`** runs at 02:45 and after `issue_all`.

### 9. Books and exports

**CSV files** (`Books.Export`, NimbleCSV):
- `invoices`, `invoice_lines`, `refunds`
- `payments`: gross, fee and net
- `summary`: billed (accrual basis), cash collected, Stripe fees, net, and month-end aging

**Storage:** `export_archives` (`kind`, `period`, `sha256`, `location`, `emailed_at`) is
immutable; regenerating creates a new version.

**Workers:**
- `MonthlyExport` (09:00, catches up from the 5th) emails the CSVs to the owner, which
  gives a readable copy outside the database. The migration plan's nightly encrypted
  `pg_dump` to R2 is the full backup, because Supabase Free has none.
- `AnnualExport` (Jan 15) exports the prior year for the books. Year-end statements go
  only to accounts set to `yearly`, through `StatementDelivery`; anyone else can be sent
  one ad hoc.

**Admin:** `/admin/exports`, plus a month dashboard showing lessons given, invoiced,
collected and outstanding.

## Cron (America/Vancouver)

| Cron | Worker |
|---|---|
| `15 2 * * *` | AutoCompleteLessons |
| `30 2 * * *` | MarkOverdue |
| `45 2 * * *` | RescoreNotices |
| `0 7 * * *` | MonthEndDrafts |
| `0 8 * * *` | StatementDelivery |
| `0 9 * * *` | IssueReminder, MonthlyExport |
| `0 9 15 1 *` | AnnualExport |

Oban cron does not backfill missed runs, so every job is a unique, idempotent catch-up.

## Risks and things to confirm

- **Supabase Free limits.**
  - A project pauses after about 7 days without real queries, and resuming is manual.
    The always-on app and Oban prevent that, and the nightly backup job doubles as pause
    detection.
  - The database cap is 500 MB (today it's 35 MB).
  - There are no platform backups, so the R2 `pg_dump` is mandatory.
  - The Data API must stay off. With it on, PostgREST would expose `public` tables, which
    have no row-level security, to anyone holding the anon key.
- **Resend inbound.** Plan limits and retention are unconfirmed. Interac templates vary by
  bank, so collect redacted real samples early. DKIM/ARC headers after Gmail forwarding are
  a scoring signal at most, never trust.
- **CRA (confirm with an accountant).**
  - Keep records for 6 years.
  - The database is in the US (Supabase `us-west-2`, chosen 2026-12-08 to sit next to
    Render). Ask the accountant whether US-hosted books are acceptable when they're
    accessible from Canada. The same question covers the other copies outside Canada
    (R2, Resend, Gmail).
  - We assume a calendar fiscal year.
  - Year-end statements are informational: the children's arts tax credit has ended.
- **Sibling matching** may create duplicate students. The admin merge handles this.

## Testing

- `mix precommit` passes on every PR.
- **Property tests (StreamData):**
  - No lesson is ever on two active lines.
  - `subtotal` equals the sum of the lines.
  - `0 ≤ paid ≤ total`, or the excess is explicit credit.
  - Status equals `recompute_status`.
  - Month windows hold across DST changes.
  - The Interac parser never crashes.
- **Trigger tests:** issued invoices can't be edited; audit and payment rows can't be
  deleted. Concurrent issues get consecutive numbers, and a rollback leaves no gap.
- **Oban:** `assert_enqueued` and `perform_job` for every worker. Cron jobs are idempotent
  when re-run.
- **Stripe:** `Req.Test` stubs for fees and refunds; duplicate events are processed once.
  Run end-to-end in dev with `stripe listen` and a test card.
- **Resend:** Svix test vectors and golden Interac fixtures. In staging, forward a real
  e-transfer and confirm the suggestion leads to a payment and a receipt.
- **Month-end dry run in dev:** seed a month of lessons, then run AutoComplete →
  MonthEndDrafts → issue → record payment → MonthlyExport. The dashboard totals must equal
  the CSV summary.
