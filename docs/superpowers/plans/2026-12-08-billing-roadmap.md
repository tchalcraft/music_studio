# Billing and bookkeeping roadmap

_2026-12-08_

**Spec:** `docs/superpowers/specs/2026-12-07-billing-bookkeeping-design.md`. Each phase gets its own
detailed implementation plan under `docs/superpowers/plans/` when it starts. Phase 1 is
`2026-12-08-billing-phase-1-foundations.md`. Each phase ships as its own PR, through a `wt` worktree and
small commits, with one Fizzy card per phase.

**Stripe check (read-only, 2026-12-08).** Card payments can't work today:
- Production runs **test** keys: `sk_test`/`pk_test` on Render.
- `STRIPE_WEBHOOK_SECRET` is **not set** on Render.
- **No** webhook endpoints are registered.
- The Stripe account (`acct_…`, CA, CAD) has `charges_enabled`, `payouts_enabled` and `details_submitted` all **false**. The owner has never finished Stripe onboarding.

## Owner review (2026-12-08): amendments now in the spec
1. **Receipt delivery preference (new).**
   - New field `billing_accounts.statement_delivery`: an `Ecto.Enum` with values `on_request` (the default), `per_lesson`, `monthly`, `yearly`.
   - One document type, **statement(account, from, to)**, serves every cadence. It lists lessons given, invoices, payments with receipt numbers, and the closing balance.
   - **Ad hoc:** an admin "Email statement…" action takes a `from`/`to` window and an optional recipient override.
   - **`StatementDelivery` worker,** daily at 08:00:
     - `per_lesson`: one email covering lessons completed since the last send.
     - `monthly`: on or after the 1st, for the previous month.
     - `yearly`: on or after Jan 15, for the previous year.
     - Idempotent through a `statement_deliveries` log, unique on `(account, cadence, period_start)`.
   - Phase 2 adds the field, and Phase 5 sends.
2. **Receipts are not emailed automatically.**
   - `record_payment` still numbers the receipt and makes it viewable at `/d/:token`.
   - The only email paths are the delivery preference, the ad hoc send, and a per-payment "Email receipt" button.
   - **Invoices are still emailed when issued.** That is how billing works, and the owner's change applies to receipts. Flag this if the assumption is wrong.
   - Fix the pay-success page copy: it currently says "a receipt will follow by email".
3. **Stripe is mocked behind a provider seam.**
   - New `MusicStudio.Billing.PaymentProvider` behaviour, implemented by `Billing.Stripe` (real) and `Billing.FakeProvider` (dev/test).
   - The fake checkout page posts a Stripe-shaped session into the **same** `Checkout.fulfill_session/1`, so going live later is just configuration.
   - In prod, card payment is **off** (`CARD_PAYMENTS_ENABLED` unset): the pay page shows e-transfer instructions instead.
   - The Fake provider and its routes are compiled only where `:fake_payments` is true, which is dev and test only.
4. **Phase reshuffle (YAGNI).**
   - The webhook inbox (`webhook_events` plus `Webhooks.ingest`) moves from Phase 1 to Phase 7 (Stripe go-live), its first real consumer.
   - Phase 7 is **deferred until the owner activates Stripe**. Owner actions: finish onboarding, switch to live keys, register the webhook, set `STRIPE_WEBHOOK_SECRET`.
5. **Fulfillment guards that don't need the ledger** move into Phase 1:
   - require `payment_status == "paid"`, matching currency, and `livemode` matching the key mode;
   - only `open`/`overdue` invoices can be paid;
   - charge `total_cents`, not `subtotal_cents`.

   "Charge the amount due" waits for the Phase 6 ledger.
6. **Unchanged gate:** the nightly encrypted R2 `pg_dump` runs before Phase 2 is deployed. It waits on the owner's `age` key.

## Phase roadmap
| # | Phase | Gate / depends on |
|---|---|---|
| 0 | Read-only checks. Stripe is done: not activated, test keys. Still to do: Resend inbound plan, Supavisor session cap. | — |
| 1 | **Foundations:** Oban, audit log, admin shell, payment-provider seam with fake checkout, fulfillment guards | — (empty tables only) |
| 2 | Billing accounts (payer identity, sibling fix, `statement_delivery`) | R2 backup running |
| 3 | Attendance: nightly auto-complete, month review | 2 |
| 4 | Monthly invoicing: drafts, issue, void/reissue, numbering, immutability | 3 |
| 5 | Customer documents: tokens, `/d/:token`, `/pay/:token`, invoice email on issue, **statements by preference plus ad hoc window** | 4 |
| 6 | Payments ledger: manual cash/e-transfer, allocations, credit, refunds, receipts (no auto email) | 4, 5 |
| 7 | Stripe go-live: webhook inbox, fees, refunds, disputes | Owner activates Stripe |
| 8 | Interac intake via Resend Inbound (suggest only) | 6; Resend inbound confirmed |
| 9 | Books: CSV exports, archive, dashboard, yearly statements for `yearly` accounts | 6 |

**Cron (America/Vancouver):**

| Time | Worker |
|---|---|
| 02:15 | AutoCompleteLessons |
| 02:30 | MarkOverdue |
| 02:45 | RescoreNotices |
| 07:00 | MonthEndDrafts |
| **08:00** | **StatementDelivery** |
| 09:00 | IssueReminder, MonthlyExport |
| Jan 15 09:00 | AnnualExport |
