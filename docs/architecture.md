# MusicStudio architecture

_Last updated 2026-12-09, after billing Phase 1 shipped (PR #55)._

This document covers the **app**: its modules, how requests reach them, and how billing and
payments flow. The project-level picture (repos, the data-ownership split, sibling
analytics/marketing projects) lives in the workspace repo's `docs/architecture.md`.

The diagrams are Mermaid with the hand-drawn look, and GitHub renders them inline.

## Contents
- [System context](#system-context)
- [Inside the app](#inside-the-app)
- [Request path and security layers](#request-path-and-security-layers)
- [Billing: where we are](#billing-where-we-are)
- [Card payment flow (mocked until go-live)](#card-payment-flow-mocked-until-go-live)
- [E-transfer and cash (today and planned)](#e-transfer-and-cash-today-and-planned)
- [Month-end automation (planned)](#month-end-automation-planned)
- [Billing data model](#billing-data-model)
- [Audit invariants](#audit-invariants)
- [Where to read more](#where-to-read-more)

## System context

```mermaid
---
config:
  look: handDrawn
  theme: neutral
---
flowchart LR
  fam(["👪 Families & students"])
  teacher(["🎻 Teacher (admin)"])

  cf["Cloudflare<br/>WAF · rate limits · Turnstile · Access"]
  app["MusicStudio<br/>Phoenix on Render Starter"]
  db[("Supabase Postgres 17<br/>via Supavisor session pooler")]

  resend["Resend<br/>email"]
  gcal["Google Calendar<br/>(service account)"]
  stripe["Stripe<br/>(test mode; mocked in dev)"]

  fam -->|"site · /book · pay page"| cf
  teacher -->|"/admin · /cms (Access sign-in)"| cf
  cf --> app
  app <--> db
  app --> resend
  app --> gcal
  app <-->|"Checkout + webhook"| stripe
```

## Inside the app

Contexts in `lib/music_studio/` hold all the business logic. The web layer in
`lib/music_studio_web/` stays thin, and so do the Oban workers: each one calls a single
context function.

```mermaid
---
config:
  look: handDrawn
  theme: neutral
---
flowchart TB
  subgraph web["MusicStudioWeb (thin)"]
    home["HomeLive<br/>marketing + inquiry"]
    book["BookingLive · BookingManageLive"]
    pay["InvoicePayLive<br/>/invoices/:id/pay"]
    hook["StripeWebhookController<br/>/webhooks/stripe"]
    admin["Admin.DashboardLive<br/>/admin"]
    fake["FakeCheckoutLive<br/>/fake-checkout/:token<br/>(dev/test only)"]
  end

  subgraph core["MusicStudio contexts"]
    leads["Leads · CRM"]
    sched["Scheduling<br/>availability, booking, ICS"]
    teach["Teaching<br/>students, lessons, enrollments"]
    cat["Catalog<br/>offerings, instruments"]
    bill["Billing<br/>invoices · payments · Checkout<br/>PaymentProvider seam"]
    audit["Audit<br/>append-only"]
    ana["Analytics<br/>events + reporting views"]
  end

  oban["Oban<br/>(no jobs yet)"]
  repo["MusicStudio.Repo"]

  home --> leads
  book --> sched --> teach
  sched --> cat
  pay --> bill
  hook --> bill
  fake --> bill
  admin -.->|"Phase 2+"| bill
  bill --> audit
  leads & sched & bill --> ana
  oban -.->|"Phase 3+"| bill
  leads & sched & teach & cat & bill & audit & ana & oban --> repo
```

| Area | Key modules |
|---|---|
| Billing | `Billing` (invoice CRUD, `invoice_reference/1`), `Billing.Checkout` (fulfills a Stripe session, with guards), `Billing.Stripe` (Req client, webhook signatures), `Billing.PaymentProvider` (behaviour), `Billing.Payments` (picks the provider, `card_payments_enabled?/0`), `Billing.FakeProvider` (dev/test only) |
| Audit | `Audit.record/3` (joins your `Ecto.Multi`), `Audit.record!/1`, `Audit.Event` |
| Jobs | Oban: Basic engine, PG notifier, queues `default: 2`, `mailers: 1`, cron in `America/Vancouver` |
| Admin | `MusicStudioWeb.Plugs.AdminAuth` (basic auth, stores the actor), `Admin.DashboardLive` |

## Request path and security layers

Admin paths have three layers, and each one would hold if another failed.

```mermaid
---
config:
  look: handDrawn
  theme: neutral
---
flowchart LR
  req(["Request"]) --> waf{"Cloudflare WAF<br/>scanner paths, methods,<br/>rate limits"}
  waf -->|"/wp-*, *.php,<br/>/administrator …"| blocked["403"]
  waf -->|"/admin, /cms"| access{"Cloudflare Access<br/>one-time email code,<br/>owners only"}
  waf -->|"public pages"| origin
  access -->|"not signed in"| login["Access login"]
  access -->|"signed in"| origin{"OriginGuard<br/>Cloudflare-only<br/>origin header"}
  origin --> basic{"AdminAuth<br/>basic auth<br/>(fails closed)"}
  origin -->|"public"| page["Public LiveViews"]
  basic -->|"ok → current_actor"| adminlv["/admin · /cms"]
```

- **WAF custom rules run before Access**, so the scanner rule carves out exactly `/admin` and
  `/admin/…`. Lookalikes such as `/administrator` stay blocked.
- LiveView joins are re-checked in `on_mount` by `OriginGuard` and
  `{AdminAuth, :require_admin}`. A raw websocket can't skip the HTTP pipeline.
- Public forms (inquiry, booking) use Turnstile plus per-IP limits through `FormGuard`.

## Billing: where we are

The build is phased. Each phase ships as its own PR. The full plan is in
`docs/superpowers/plans/2026-12-08-billing-roadmap.md`.

```mermaid
---
config:
  look: handDrawn
  theme: neutral
---
flowchart LR
  p1["✅ P1 Foundations<br/>Oban · audit · /admin<br/>mocked card checkout"]
  gate{{"🔒 Gate: nightly encrypted<br/>backup to R2"}}
  p2["P2 Billing accounts<br/>+ statement preference"]
  p3["P3 Attendance<br/>nightly auto-complete"]
  p4["P4 Monthly invoicing"]
  p5["P5 Documents<br/>+ statements"]
  p6["P6 Payments ledger<br/>cash / e-transfer"]
  p7["P7 Stripe go-live<br/>(after Stripe activation)"]
  p8["P8 Interac email<br/>matching"]
  p9["P9 Books & exports"]

  p1 --> gate --> p2 --> p3 --> p4 --> p5 --> p6
  p6 --> p7
  p6 --> p8
  p6 --> p9
```

Decisions so far:
- **Billing cadence:** monthly in arrears. Only *completed* lessons are billed; no-shows and
  cancellations are not.
- **Tax:** none. The studio is not GST-registered, but `tax_cents` is kept for the future.
- **Receipts and statements:** not emailed by default. Each account has a delivery preference
  (`on_request` / `per_lesson` / `monthly` / `yearly`), and the teacher can send any date
  window ad hoc. Invoices are emailed when issued.
- **Card payments:** off in production until Stripe is activated and Phase 7 ships.

## Card payment flow (mocked until go-live)

The pay page calls whichever provider `Billing.Payments.provider/0` returns. In dev and test
that's the **Fake** provider. Its "Simulate success" button feeds a Stripe-shaped session into
the same `Checkout.fulfill_session/1` that the real webhook uses, so going live changes only
configuration.

```mermaid
---
config:
  look: handDrawn
  theme: neutral
---
sequenceDiagram
  actor Payer
  participant Pay as InvoicePayLive
  participant Prov as PaymentProvider<br/>(Stripe | Fake)
  participant Hook as Webhook / FakeCheckoutLive
  participant Co as Checkout.fulfill_session
  participant DB as Postgres

  Payer->>Pay: open pay page
  alt card payments off (prod today)
    Pay-->>Payer: Interac e-Transfer instructions + Reference
  else card payments on
    Payer->>Pay: "Pay now"
    Pay->>Pay: re-fetch invoice · open/overdue · total > 0
    Pay->>Prov: create_checkout_session(invoice, total_cents, card only)
    Prov-->>Payer: hosted checkout (Stripe) or /fake-checkout (dev)
    Payer->>Hook: pays → signed webhook (or "Simulate success")
    Hook->>Co: session
    Co->>Co: guards: paid? currency? livemode? payable?
    alt any guard fails
      Co-->>Hook: {:error, reason}
      Hook->>DB: audit "payment.refused" (+ loud log)
      Hook-->>Hook: 200 (permanent, Stripe stops retrying)
    else ok
      Co->>DB: one transaction: Payment + invoice → paid + audit "invoice.paid"
    end
  end
```

Before switching on `CARD_PAYMENTS_ENABLED=true`, follow the runbook's go-live checklist.
It is gated on Phase 7, which adds unallocated credit and an owner alert for refused
payments.

## E-transfer and cash (today and planned)

```mermaid
---
config:
  look: handDrawn
  theme: neutral
---
flowchart LR
  fam(["Payer"]) -->|"Interac e-Transfer<br/>memo: Reference"| bank["Teacher's bank"]
  bank -->|"notification email"| gmail["Studio Gmail"]
  gmail -.->|"P8: filter → forward"| inbound["Resend Inbound<br/>→ signed webhook"]
  inbound -.->|"parse + score"| suggest["Suggested match"]
  suggest -.->|"teacher confirms"| ledger["P6: Payments ledger<br/>allocations · receipts"]
  cash(["Cash"]) -.->|"P6: /admin/payments/new"| ledger
```

Today, e-transfers are reconciled by hand. Phase 6 adds the admin entry screen and the
ledger. Phase 8 adds automatic *suggestions* from Interac emails. A suggestion never marks
anything paid on its own; the teacher always confirms.

## Month-end automation (planned)

All jobs run in `America/Vancouver` time. Each one is an idempotent **catch-up**, because
Oban cron doesn't backfill runs missed during a deploy.

```mermaid
---
config:
  look: handDrawn
  theme: neutral
---
flowchart LR
  a["02:15<br/>AutoCompleteLessons<br/>(P3)"] --> b["02:30<br/>MarkOverdue<br/>(P6)"] --> c["02:45<br/>RescoreNotices<br/>(P8)"]
  c --> d["07:00<br/>MonthEndDrafts<br/>(P4)"] --> e["08:00<br/>StatementDelivery<br/>(P5)"] --> f["09:00<br/>IssueReminder ·<br/>MonthlyExport (P4/P9)"]
  g["Jan 15 09:00<br/>AnnualExport (P9)"]
```

Issuing invoices stays a **manual** review step. `MonthEndDrafts` only prepares the drafts
and emails the teacher a link to review them.

## Billing data model

The current tables are below. Phase 1 added `audit_events`. Later phases add billing
accounts, numbering, allocations, refunds, statements and inbound email, as listed in the
spec.

```mermaid
---
config:
  look: handDrawn
  theme: neutral
---
erDiagram
  STUDENT ||--o{ LESSON : takes
  GUARDIAN |o--o{ STUDENT : "pays for (optional)"
  INVOICE ||--o{ INVOICE_LINE_ITEM : has
  LESSON |o--o{ INVOICE_LINE_ITEM : "billed as (P4)"
  INVOICE ||--o{ PAYMENT : "paid by"
  AUDIT_EVENT }o..o| INVOICE : "describes (subject)"

  INVOICE {
    uuid id
    enum status "draft|open|paid|void|overdue"
    int subtotal_cents
    int tax_cents
    int total_cents "derived = subtotal + tax when omitted"
    string currency "CAD"
  }
  PAYMENT {
    uuid id
    enum method "cash|e_transfer|card|stripe|other"
    int amount_cents
    string stripe_checkout_session_id "unique"
  }
  LESSON {
    uuid id
    enum status "scheduled|completed|cancelled|no_show|rescheduled"
    int price_cents "snapshot from offering"
  }
  AUDIT_EVENT {
    uuid id
    timestamp occurred_at
    string actor "admin:<user> | system:<Worker> | stripe | …"
    string action "invoice.paid | payment.refused | …"
    string subject_type
    uuid subject_id
    jsonb changes
  }
```

## Audit invariants

These apply to every phase. Most are enforced in the database, not just in code.

1. **The audit log is append-only.** Triggers reject `UPDATE`, `DELETE` and `TRUNCATE` on
   `audit_events`. *(Shipped in P1.)*
2. **Every billing change writes an audit row in the same transaction** through
   `Audit.record/3`. If the audit insert fails, the change rolls back. *(P1 covers Stripe
   fulfillment; later phases extend this to their own writes.)*
3. **Issued invoices are immutable,** and corrections go through void and reissue. **Payments
   are never hard-deleted;** they are voided with a reason. *(P4/P6.)*
4. **Numbers are near-gapless:** `INV-YYYY-NNNN` and `R-YYYY-NNNN`, assigned at issue time.
   *(P4/P6.)*
5. **A lesson is billed at most once,** enforced by a unique index on active line items.
   *(P4.)*

## Where to read more

| Doc | What's in it |
|---|---|
| `docs/superpowers/specs/2026-12-07-billing-bookkeeping-design.md` | The billing spec, with owner decisions and amendments |
| `docs/superpowers/plans/2026-12-08-billing-roadmap.md` | All billing phases, with gates |
| `docs/superpowers/plans/2026-12-08-billing-phase-1-foundations.md` | What Phase 1 built, task by task |
| `docs/runbook.md` | Operations: services, env vars, Stripe go-live checklist, Oban |
| `docs/user-journey.md` | Visitor and teacher journeys |
| `CHANGELOG.md` | What shipped, and when |
