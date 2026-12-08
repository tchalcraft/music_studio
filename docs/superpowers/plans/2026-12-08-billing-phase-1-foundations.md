# Billing Phase 1: Foundations Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task by task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Lay billing's foundations: Oban, an append-only audit log, an authenticated `/admin` shell that knows its actor, and a payment-provider seam whose fake checkout runs the real fulfillment path. Ship none of the billing data yet.

**Architecture:**
- Oban (Basic engine, PG notifier) is supervised in the existing app and uses the Repo pool.
- `MusicStudio.Audit` writes required rows inside the caller's `Ecto.Multi`. A DB trigger makes them immutable.
- `/admin` reuses `AdminAuth` basic auth, now storing the username.
- Card payment goes through `Billing.Payments.provider/0`: Stripe in prod (switched off), Fake in dev/test.

**Tech stack:** Elixir 1.18 / OTP 28, Phoenix 1.7, LiveView 1.2, Ecto on Supabase Postgres 17 (Supavisor session pooler), Oban 2.24, Req, Swoosh.

**Spec:** `docs/superpowers/specs/2026-12-07-billing-bookkeeping-design.md` (amended 2026-12-08).

## Global constraints
- Toolchain: always run `mise exec -- mix …` from `music_studio.billing-bookkeeping/`. Bare `mix` is the wrong toolchain.
- Gate: `mise exec -- mix precommit` exits 0 before the PR. It runs compile with warnings as errors, skills.check, format, credo --strict, sobelow and test.
- `POOL_SIZE` stays at 5. Oban queues are `default: 2` and `mailers: 1`.
- Notifier `Oban.Notifiers.PG`, `insert_trigger: false`, cron timezone `America/Vancouver`.
- Money is integer cents with a currency string. Primary keys are UUIDv7 (`use MusicStudio.Schema`, migration `add :id, :uuid, primary_key: true`).
- No Fake payment code or routes in prod. Prod card payments stay off unless `CARD_PAYMENTS_ENABLED=true`.
- Commits:
  - Subject: imperative, ≤72 characters. Body: why.
  - Trailer: `Co-authored-by: Isaac <no-reply@databricks.com>`.
  - Committed through the jj workspace (`git commit` fails on the tty hook; `--no-verify` is forbidden).
- CHANGELOG: one line under **Unreleased** for ops-visible changes.

## Review focus (failure modes no happy-path test covers)
1. **Audit rows edited or deleted through the Repo,** for example by a future admin "fix" button. The trigger must reject UPDATE and DELETE. Task 2 tests both.
2. **A billing Multi that rolls back must take its audit row with it,** and a failed audit insert must roll back the billing change. Task 2 tests both.
3. **A forged or replayed fake-checkout token, or one for another invoice,** must not record a payment. Task 4 tests a tampered token and a re-submit (idempotent through the session id).
4. **A Stripe session that isn't `paid`, or has the wrong currency, or whose `livemode` doesn't match the key mode,** must record nothing. Task 5 tests each.
5. **Paying a `draft`, `void` or `paid` invoice:** the pay page shows no button and fulfillment refuses (and logs). Tasks 4 and 5 test this.

---

### Task 1: Install and supervise Oban

**Files:**
- Modify: `mix.exs` (deps), `config/config.exs`, `config/dev.exs`, `config/test.exs`, `lib/music_studio/application.ex`, `test/support/data_case.ex`, `test/support/conn_case.ex`
- Create: `priv/repo/migrations/20261208120000_add_oban_jobs_table.exs`, `test/music_studio/oban_setup_test.exs`

**Interfaces:** Produces a running `Oban` instance named `Oban`. `use Oban.Testing, repo: MusicStudio.Repo` is available in every DataCase/ConnCase test (`assert_enqueued/1`, `perform_job/2`).

- [ ] **Step 1: Write the failing test**
```elixir
# test/music_studio/oban_setup_test.exs
defmodule MusicStudio.ObanSetupTest do
  use MusicStudio.DataCase, async: true

  defmodule EchoWorker do
    use Oban.Worker, queue: :default
    @impl Oban.Worker
    def perform(%Oban.Job{args: %{"n" => n}}), do: {:ok, n}
  end

  test "Oban uses the app repo, the in-node notifier and the small queues" do
    conf = Oban.config()
    assert conf.repo == MusicStudio.Repo
    assert conf.notifier == Oban.Notifiers.PG
    assert conf.testing == :manual

    configured = Application.fetch_env!(:music_studio, Oban)
    assert configured[:queues] == [default: 2, mailers: 1]
    assert configured[:insert_trigger] == false
  end

  test "jobs persist to oban_jobs and run on demand" do
    {:ok, _job} = %{n: 7} |> EchoWorker.new() |> Oban.insert()
    assert_enqueued worker: EchoWorker, args: %{n: 7}
    assert {:ok, 7} = perform_job(EchoWorker, %{n: 7})
  end
end
```
- [ ] **Step 2: Run it to confirm it fails.** `mise exec -- mix test test/music_studio/oban_setup_test.exs`. Expected: compile error, `Oban.Worker` is undefined.
- [ ] **Step 3: Add the deps.** In `mix.exs` `deps/0`, after `{:req, "~> 0.5"},`:
```elixir
      # Durable background jobs + cron (billing month-end, statements, exports).
      {:oban, "~> 2.24"},
```
Run `mise exec -- mix deps.get`.
- [ ] **Step 4: Add the migration.**
```elixir
# priv/repo/migrations/20261208120000_add_oban_jobs_table.exs
defmodule MusicStudio.Repo.Migrations.AddObanJobsTable do
  use Ecto.Migration

  def up, do: Oban.Migration.up(version: 14)

  # Roll all the way back regardless of the version migrated up to.
  def down, do: Oban.Migration.down(version: 1)
end
```
Check the version against the installed release: in `mise exec -- iex -S mix` run `Oban.Migrations.Postgres.current_version()`. If it isn't 14, pin whatever it reports.
- [ ] **Step 5: Configure.** In `config/config.exs`, after the Stripe block:
```elixir
# Background jobs (MusicStudio.Workers.*). One node behind Supavisor: the PG notifier keeps
# notifications in-node, so nothing depends on database LISTEN/NOTIFY. Queues are small
# because they share the Repo pool (POOL_SIZE 5) with web requests.
config :music_studio, Oban,
  engine: Oban.Engines.Basic,
  repo: MusicStudio.Repo,
  notifier: Oban.Notifiers.PG,
  insert_trigger: false,
  queues: [default: 2, mailers: 1],
  shutdown_grace_period: :timer.seconds(20),
  lifeline: [rescue_after: {30, :minutes}],
  pruner: [max_age: {30, :day}],
  cron: [timezone: "America/Vancouver", crontab: []]
```
In `config/test.exs`: `config :music_studio, Oban, testing: :manual`.

In `config/dev.exs`, next to `dev_routes`. Dev shares a real database, so cron stays off unless asked for:
```elixir
unless System.get_env("OBAN_DEV_CRON") == "1" do
  config :music_studio, Oban, cron: [timezone: "America/Vancouver", crontab: []]
end
```
- [ ] **Step 6: Supervise it.** In `lib/music_studio/application.ex`, insert after the `MusicStudio.RateLimit` child:
```elixir
      # Background jobs + cron. Before Beacon/Endpoint so web code can enqueue.
      {Oban, Application.fetch_env!(:music_studio, Oban)},
```
- [ ] **Step 7: Wire up the test helpers.** In both `test/support/data_case.ex` and `test/support/conn_case.ex`, inside `using do quote do … end end`, add `use Oban.Testing, repo: MusicStudio.Repo`.
- [ ] **Step 8: Run the tests.** Run the test file, then the whole suite: `mise exec -- mix test test/music_studio/oban_setup_test.exs && mise exec -- mix test`. Expected: both pass.
- [ ] **Step 9: Commit** with subject "Add Oban for durable background jobs" and a why-body ("month-end billing needs retries, uniqueness and Vancouver-time cron; PG notifier because LISTEN/NOTIFY isn't reliable through the pooler").

### Task 2: Append-only audit log

**Files:**
- Create: `priv/repo/migrations/20261208120100_create_audit_events.exs`, `lib/music_studio/audit.ex`, `lib/music_studio/audit/event.ex`, `test/music_studio/audit_test.exs`

**Interfaces:**
- Produces:
  - `MusicStudio.Audit.record(multi :: Ecto.Multi.t(), name :: atom(), attrs :: map() | (map() -> map())) :: Ecto.Multi.t()`
  - `MusicStudio.Audit.record!(attrs :: map()) :: MusicStudio.Audit.Event.t()`
- The attrs keys are `:actor` (required; `~r/^(admin|system|stripe|resend|customer)(:.+)?$/`), `:action` (required), `:subject_type` (required), `:subject_id`, `:changes` (map), `:reason`, `:request_id`.

- [ ] **Step 1: Write the failing tests**
```elixir
# test/music_studio/audit_test.exs
defmodule MusicStudio.AuditTest do
  use MusicStudio.DataCase, async: true

  alias Ecto.Multi
  alias MusicStudio.Audit
  alias MusicStudio.Audit.Event

  @attrs %{actor: "admin:tristan", action: "invoice.void", subject_type: "invoice",
           subject_id: UUIDv7.generate(), changes: %{"status" => ["open", "void"]},
           reason: "Duplicate"}

  test "record!/1 stores an event stamped with occurred_at" do
    event = Audit.record!(@attrs)
    assert %Event{actor: "admin:tristan", action: "invoice.void"} = event
    assert %DateTime{} = event.occurred_at
  end

  test "rejects an actor outside the known kinds" do
    assert_raise Ecto.InvalidChangesetError, fn -> Audit.record!(%{@attrs | actor: "bob"}) end
  end

  test "rows can't be updated or deleted, even through the Repo" do
    event = Audit.record!(@attrs)

    assert_raise Postgrex.Error, ~r/append-only/, fn ->
      event |> Ecto.Changeset.change(reason: "edited") |> Repo.update()
    end

    assert_raise Postgrex.Error, ~r/append-only/, fn -> Repo.delete(event) end
  end

  test "the audit row commits and rolls back with its Multi" do
    rollback =
      Multi.new()
      |> Audit.record(:audit, @attrs)
      |> Multi.run(:boom, fn _repo, _ -> {:error, :nope} end)
      |> Repo.transaction()

    assert {:error, :boom, :nope, _} = rollback
    assert Repo.aggregate(Event, :count) == 0

    assert {:ok, %{audit: %Event{}}} = Multi.new() |> Audit.record(:audit, @attrs) |> Repo.transaction()
  end

  test "a function builds attrs from earlier Multi results" do
    {:ok, %{audit: event}} =
      Multi.new()
      |> Multi.put(:subject_id, @attrs.subject_id)
      |> Audit.record(:audit, fn %{subject_id: id} -> %{@attrs | subject_id: id} end)
      |> Repo.transaction()

    assert event.subject_id == @attrs.subject_id
  end
end
```
- [ ] **Step 2: Run it to confirm it fails.** `mise exec -- mix test test/music_studio/audit_test.exs`. Expected: `MusicStudio.Audit` is undefined.
- [ ] **Step 3: Write the migration**
```elixir
# priv/repo/migrations/20261208120100_create_audit_events.exs
defmodule MusicStudio.Repo.Migrations.CreateAuditEvents do
  use Ecto.Migration

  def up do
    create table(:audit_events, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :occurred_at, :utc_datetime_usec, null: false
      add :actor, :text, null: false
      add :action, :text, null: false
      add :subject_type, :text, null: false
      add :subject_id, :uuid
      add :changes, :map, null: false, default: %{}
      add :reason, :text
      add :request_id, :text
    end

    create index(:audit_events, [:subject_type, :subject_id])
    create index(:audit_events, [:occurred_at])

    execute """
    CREATE FUNCTION audit_events_append_only() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'audit_events is append-only';
    END
    $$;
    """

    execute """
    CREATE TRIGGER audit_events_no_update_delete
    BEFORE UPDATE OR DELETE ON audit_events
    FOR EACH ROW EXECUTE FUNCTION audit_events_append_only();
    """
  end

  def down do
    drop table(:audit_events)
    execute "DROP FUNCTION audit_events_append_only()"
  end
end
```
- [ ] **Step 4: Write the schema and context**
```elixir
# lib/music_studio/audit/event.ex
defmodule MusicStudio.Audit.Event do
  @moduledoc "One immutable audit record: who did what to which billing subject, and why."
  use MusicStudio.Schema
  import Ecto.Changeset

  @actor_format ~r/^(admin|system|stripe|resend|customer)(:.+)?$/

  schema "audit_events" do
    field :occurred_at, :utc_datetime_usec
    field :actor, :string
    field :action, :string
    field :subject_type, :string
    field :subject_id, UUIDv7
    field :changes, :map, default: %{}
    field :reason, :string
    field :request_id, :string
  end

  @doc false
  def changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:actor, :action, :subject_type, :subject_id, :changes, :reason, :request_id])
    |> put_change(:occurred_at, DateTime.utc_now())
    |> validate_required([:actor, :action, :subject_type])
    |> validate_format(:actor, @actor_format)
  end
end
```
```elixir
# lib/music_studio/audit.ex
defmodule MusicStudio.Audit do
  @moduledoc """
  Append-only audit trail for billing (CRA/audit record). Unlike `MusicStudio.Analytics`,
  recording is **required**: `record/3` joins the caller's `Ecto.Multi`, so the audit row
  and the change it describes commit or roll back together. A database trigger rejects
  UPDATE/DELETE on `audit_events`.

  Actors: `"admin:<username>"`, `"system:<Worker>"`, `"stripe"`, `"resend"`, `"customer"`.
  """
  alias Ecto.Multi
  alias MusicStudio.Audit.Event
  alias MusicStudio.Repo

  @spec record(Multi.t(), atom(), map() | (map() -> map())) :: Multi.t()
  def record(%Multi{} = multi, name, attrs_fun) when is_function(attrs_fun, 1) do
    Multi.insert(multi, name, fn changes -> Event.changeset(attrs_fun.(changes)) end)
  end

  def record(%Multi{} = multi, name, attrs) when is_map(attrs) do
    Multi.insert(multi, name, Event.changeset(attrs))
  end

  @spec record!(map()) :: Event.t()
  def record!(attrs), do: attrs |> Event.changeset() |> Repo.insert!()
end
```
- [ ] **Step 5: Run the tests.** `mise exec -- mix test test/music_studio/audit_test.exs`. Expected: 5 pass.
- [ ] **Step 6: Commit** with subject "Add an append-only audit log for billing changes".

### Task 3: Admin shell with a known actor

**Files:**
- Modify: `lib/music_studio_web/plugs/admin_auth.ex`, `lib/music_studio_web/router.ex`, `test/music_studio_web/plugs/security_plugs_test.exs`
- Create: `lib/music_studio_web/live/admin/dashboard_live.ex`, `test/music_studio_web/live/admin/dashboard_live_test.exs`

**Interfaces:**
- Produces:
  - session key `"admin_user"`;
  - `socket.assigns.current_actor`, set by `AdminAuth.on_mount(:require_admin, …)` as `"admin:<username>"`;
  - the `/admin` scope (`MusicStudioWeb.Admin`) in `live_session :admin`.
- Later phases add routes there.

- [ ] **Step 1: Write the failing tests**
```elixir
# test/music_studio_web/live/admin/dashboard_live_test.exs
defmodule MusicStudioWeb.Admin.DashboardLiveTest do
  use MusicStudioWeb.ConnCase

  import Phoenix.LiveViewTest

  defp authed(conn),
    do: put_req_header(conn, "authorization", Plug.BasicAuth.encode_basic_auth("admin", "test-admin-password"))

  test "rejects anonymous visitors", %{conn: conn} do
    conn = get(conn, ~p"/admin")
    assert conn.status == 401
  end

  test "rejects wrong credentials", %{conn: conn} do
    conn =
      conn
      |> put_req_header("authorization", Plug.BasicAuth.encode_basic_auth("admin", "nope"))
      |> get(~p"/admin")

    assert conn.status == 401
  end

  test "shows the studio admin to the signed-in admin, naming the actor", %{conn: conn} do
    {:ok, view, _html} = conn |> authed() |> live(~p"/admin")
    assert has_element?(view, "#admin-dashboard h1", "Studio admin")
    assert has_element?(view, "#admin-actor", "admin:admin")
  end
end
```
Also extend the existing `on_mount` test in `security_plugs_test.exs`:
```elixir
    test "on_mount assigns the admin actor from the session" do
      socket = %Phoenix.LiveView.Socket{}
      session = %{"admin_authenticated" => true, "admin_user" => "tristan"}
      assert {:cont, socket} = AdminAuth.on_mount(:require_admin, %{}, session, socket)
      assert socket.assigns.current_actor == "admin:tristan"
    end
```
Then change the existing `assert {:cont, ^socket}` there to `assert {:cont, _}`, because the socket now gains an assign.
- [ ] **Step 2: Run it to confirm it fails.** `mise exec -- mix test test/music_studio_web/live/admin test/music_studio_web/plugs/security_plugs_test.exs`. Expected: `/admin` falls through to the Beacon catch-all, and the actor assertion fails.
- [ ] **Step 3: Update `AdminAuth`.** In `call/2`, success branch:
```elixir
      conn
      |> put_session(@session_key, true)
      |> put_session(@user_key, username)
```
Add `@user_key "admin_user"`. In the failure branch, also `delete_session(@user_key)`. Replace `on_mount/4`:
```elixir
  def on_mount(:require_admin, _params, session, socket) do
    if session[@session_key] == true do
      {:cont, Phoenix.Component.assign(socket, :current_actor, "admin:" <> (session[@user_key] || "unknown"))}
    else
      {:halt, Phoenix.LiveView.redirect(socket, to: "/")}
    end
  end
```
Update the moduledoc: the gate now covers `/cms` and `/admin`.
- [ ] **Step 4: Add the routes.** In `router.ex`, add a pipeline and a scope **before** the Beacon LiveAdmin scope:
```elixir
  pipeline :admin do
    plug MusicStudioWeb.Plugs.AdminAuth
  end

  # Studio admin (billing, attendance, payments). Basic auth; LiveView joins re-checked.
  scope "/admin", MusicStudioWeb.Admin do
    pipe_through [:browser, :admin]

    live_session :admin,
      on_mount: [MusicStudioWeb.Plugs.OriginGuard, {MusicStudioWeb.Plugs.AdminAuth, :require_admin}] do
      live "/", DashboardLive, :index
    end
  end
```
- [ ] **Step 5: Write the LiveView**
```elixir
# lib/music_studio_web/live/admin/dashboard_live.ex
defmodule MusicStudioWeb.Admin.DashboardLive do
  @moduledoc "Studio admin home. Billing, attendance and payments pages hang off /admin."
  use MusicStudioWeb, :live_view

  @impl true
  def mount(_params, _session, socket), do: {:ok, assign(socket, :page_title, "Studio admin")}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <section id="admin-dashboard" class="ms-section">
        <h1 class="ms-card__title">Studio admin</h1>
        <p class="ms-note">Signed in as <span id="admin-actor">{@current_actor}</span></p>
      </section>
    </Layouts.app>
    """
  end
end
```
(If `Layouts.app` needs `current_scope`, pass `current_scope={nil}`; it's optional in `layouts.ex:32`.)
- [ ] **Step 6: Run the tests.** Run the two test paths from Step 2, then the full suite. Expected: all pass.
- [ ] **Step 7: Commit** with subject "Add an authenticated /admin shell that records the actor".

### Task 4: Payment-provider seam with a fake checkout (Stripe mocked)

**Files:**
- Create: `lib/music_studio/billing/payment_provider.ex`, `lib/music_studio/billing/payments.ex`, `lib/music_studio/billing/fake_provider.ex`, `lib/music_studio_web/live/fake_checkout_live.ex`, `test/music_studio/billing/fake_provider_test.exs`, `test/music_studio_web/live/fake_checkout_live_test.exs`
- Modify: `lib/music_studio/billing/stripe.ex` (add `@behaviour`), `lib/music_studio_web/live/invoice_pay_live.ex`, `lib/music_studio_web/router.ex`, `config/config.exs`, `config/dev.exs`, `config/test.exs`, `config/runtime.exs`, `test/music_studio_web/live/invoice_pay_live_test.exs`

**Interfaces:**
- `MusicStudio.Billing.PaymentProvider` callback: `create_checkout_session(Invoice.t(), keyword()) :: {:ok, %{id: String.t(), url: String.t()}} | {:error, term()}`. Opts include `:success_url` and `:cancel_url`.
- `MusicStudio.Billing.Payments.provider() :: module()` and `Payments.card_payments_enabled?() :: boolean()`.
- `MusicStudio.Billing.FakeProvider.session_for(token :: String.t()) :: {:ok, map()} | {:error, :invalid_token}`. It returns a Stripe-shaped session map for `Checkout.fulfill_session/1`.
- Config: `config :music_studio, :payments, provider: …, card_payments_enabled: …`, plus `config :music_studio, fake_payments: true` (dev and test only, read with `compile_env`).

- [ ] **Step 1: Write the failing tests**
```elixir
# test/music_studio/billing/fake_provider_test.exs
defmodule MusicStudio.Billing.FakeProviderTest do
  use MusicStudio.DataCase, async: true

  alias MusicStudio.Billing
  alias MusicStudio.Billing.FakeProvider

  setup do
    {:ok, invoice} =
      Billing.create_invoice(%{status: :open, currency: "CAD", subtotal_cents: 7000, total_cents: 7000})

    %{invoice: invoice}
  end

  test "opens a local fake checkout carrying a signed token", %{invoice: invoice} do
    assert {:ok, %{id: "cs_fake_" <> _, url: url}} =
             FakeProvider.create_checkout_session(invoice, success_url: "http://x/s", cancel_url: "http://x/c")

    assert url =~ "/fake-checkout/"
  end

  test "the token round-trips to a Stripe-shaped paid session for that invoice", %{invoice: invoice} do
    {:ok, %{id: id, url: url}} =
      FakeProvider.create_checkout_session(invoice, success_url: "s", cancel_url: "c")

    token = url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()
    assert {:ok, session} = FakeProvider.session_for(token)

    assert %{"id" => ^id, "client_reference_id" => inv_id, "amount_total" => 7000,
             "currency" => "cad", "payment_status" => "paid", "livemode" => false} = session
    assert inv_id == invoice.id
  end

  test "a tampered token is rejected" do
    assert {:error, :invalid_token} = FakeProvider.session_for("not-a-token")
  end
end
```
```elixir
# test/music_studio_web/live/fake_checkout_live_test.exs
defmodule MusicStudioWeb.FakeCheckoutLiveTest do
  use MusicStudioWeb.ConnCase

  import Phoenix.LiveViewTest

  alias MusicStudio.Billing
  alias MusicStudio.Billing.{FakeProvider, Payment}

  test "simulating success records a :stripe payment once and marks the invoice paid", %{conn: conn} do
    {:ok, invoice} =
      Billing.create_invoice(%{status: :open, currency: "CAD", subtotal_cents: 5000, total_cents: 5000})

    {:ok, %{url: url}} = FakeProvider.create_checkout_session(invoice, success_url: "/ok", cancel_url: "/no")
    path = URI.parse(url).path

    {:ok, view, _} = live(conn, path)
    assert {:error, {:redirect, %{to: "/ok"}}} = view |> element("#fake-pay-success") |> render_click()

    {:ok, view, _} = live(conn, path)
    view |> element("#fake-pay-success") |> render_click()

    assert [%Payment{method: :stripe, amount_cents: 5000}] = Repo.all(Payment)
    assert Billing.get_invoice(invoice.id).status == :paid
  end
end
```
Add to `test/music_studio_web/live/invoice_pay_live_test.exs`:
```elixir
  test "with card payments off, shows e-transfer instructions and no pay button", %{conn: conn} do
    Application.put_env(:music_studio, :payments,
      Keyword.put(Application.fetch_env!(:music_studio, :payments), :card_payments_enabled, false))
    on_exit(fn ->
      Application.put_env(:music_studio, :payments,
        Keyword.put(Application.fetch_env!(:music_studio, :payments), :card_payments_enabled, true))
    end)

    invoice = create_invoice(:open)
    {:ok, view, _} = live(conn, ~p"/invoices/#{invoice.id}/pay")
    refute has_element?(view, "#pay-now")
    assert has_element?(view, "#pay-by-etransfer")
  end

  test "a draft invoice can't be paid", %{conn: conn} do
    invoice = create_invoice(:draft)
    {:ok, view, _} = live(conn, ~p"/invoices/#{invoice.id}/pay")
    refute has_element?(view, "#pay-now")
  end
```
That test file changes env, so it must not be `async: true`. It already isn't.
- [ ] **Step 2: Run it to confirm it fails.** `mise exec -- mix test test/music_studio/billing/fake_provider_test.exs test/music_studio_web/live/fake_checkout_live_test.exs test/music_studio_web/live/invoice_pay_live_test.exs`. Expected: modules are undefined, and no route matches `/fake-checkout`.
- [ ] **Step 3: Write the behaviour and the selector**
```elixir
# lib/music_studio/billing/payment_provider.ex
defmodule MusicStudio.Billing.PaymentProvider do
  @moduledoc "Card-payment provider seam: real Stripe in prod, `FakeProvider` in dev/test."
  alias MusicStudio.Billing.Invoice

  @callback create_checkout_session(Invoice.t(), keyword()) ::
              {:ok, %{id: String.t(), url: String.t()}} | {:error, term()}
end
```
```elixir
# lib/music_studio/billing/payments.ex
defmodule MusicStudio.Billing.Payments do
  @moduledoc """
  Which card-payment provider to use and whether card payment is offered at all. Card
  payment stays off in prod until Stripe is activated (`CARD_PAYMENTS_ENABLED=true`); until
  then the pay page shows Interac e-Transfer instructions.
  """
  def provider, do: config()[:provider] || MusicStudio.Billing.Stripe
  def card_payments_enabled?, do: config()[:card_payments_enabled] == true
  defp config, do: Application.get_env(:music_studio, :payments, [])
end
```
Add `@behaviour MusicStudio.Billing.PaymentProvider` and `@impl true` on `create_checkout_session/2` in `billing/stripe.ex`.
- [ ] **Step 4: Write the fake provider**
```elixir
# lib/music_studio/billing/fake_provider.ex
if Application.compile_env(:music_studio, :fake_payments, false) do
  defmodule MusicStudio.Billing.FakeProvider do
    @moduledoc """
    Stripe stand-in for dev/test (never compiled in prod). Checkout opens a local page whose
    "Simulate success" feeds a Stripe-shaped session into the real `Checkout.fulfill_session/1`,
    so swapping in live Stripe later changes only configuration.
    """
    @behaviour MusicStudio.Billing.PaymentProvider

    use MusicStudioWeb, :verified_routes

    alias MusicStudio.Billing.Invoice

    @salt "fake checkout"
    @max_age 3600

    @impl true
    def create_checkout_session(%Invoice{} = invoice, opts) do
      id = "cs_fake_" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

      claims = %{
        "id" => id,
        "invoice_id" => invoice.id,
        "amount" => invoice.total_cents,
        "currency" => String.downcase(invoice.currency || "cad"),
        "success_url" => Keyword.fetch!(opts, :success_url),
        "cancel_url" => Keyword.fetch!(opts, :cancel_url)
      }

      token = Phoenix.Token.sign(MusicStudioWeb.Endpoint, @salt, claims)
      {:ok, %{id: id, url: url(~p"/fake-checkout/#{token}")}}
    end

    @doc "Decodes a checkout token into a paid, Stripe-shaped Checkout Session map."
    def session_for(token) do
      case Phoenix.Token.verify(MusicStudioWeb.Endpoint, @salt, token, max_age: @max_age) do
        {:ok, c} ->
          {:ok,
           %{"id" => c["id"], "client_reference_id" => c["invoice_id"],
             "metadata" => %{"invoice_id" => c["invoice_id"]}, "amount_total" => c["amount"],
             "currency" => c["currency"], "payment_status" => "paid", "livemode" => false,
             "payment_intent" => "pi_fake_" <> String.replace_prefix(c["id"], "cs_fake_", ""),
             "total_details" => %{"amount_tax" => 0},
             "success_url" => c["success_url"], "cancel_url" => c["cancel_url"]}}

        {:error, _} ->
          {:error, :invalid_token}
      end
    end
  end
end
```
- [ ] **Step 5: Write the fake checkout LiveView and its route.**
```elixir
# lib/music_studio_web/live/fake_checkout_live.ex
if Application.compile_env(:music_studio, :fake_payments, false) do
  defmodule MusicStudioWeb.FakeCheckoutLive do
    @moduledoc "Dev/test-only stand-in for Stripe's hosted Checkout page."
    use MusicStudioWeb, :live_view

    alias MusicStudio.Billing.{Checkout, FakeProvider}

    @impl true
    def mount(%{"token" => token}, _session, socket) do
      {:ok, assign(socket, session: FakeProvider.session_for(token), page_title: "Fake checkout")}
    end

    @impl true
    def handle_event("success", _params, %{assigns: %{session: {:ok, s}}} = socket) do
      {:ok, _} = Checkout.fulfill_session(s)
      {:noreply, go(socket, s["success_url"])}
    end

    def handle_event("cancel", _params, %{assigns: %{session: {:ok, s}}} = socket),
      do: {:noreply, go(socket, s["cancel_url"])}

    # Real return URLs are absolute (`url(~p"…")`); tests use local paths.
    defp go(socket, "/" <> _ = path), do: redirect(socket, to: path)
    defp go(socket, url), do: redirect(socket, external: url)

    @impl true
    def render(assigns) do
      ~H"""
      <div class="ms-root"><main class="ms-section"><div class="ms-container" style="max-width:32rem">
        <%= case @session do %>
          <% {:ok, s} -> %>
            <div class="ms-card" id="fake-checkout">
              <h1 class="ms-card__title">Test checkout (no real money)</h1>
              <p class="ms-note">Amount: {s["amount_total"]} cents {String.upcase(s["currency"])}</p>
              <button id="fake-pay-success" class="ms-btn" phx-click="success">Simulate success</button>
              <button id="fake-pay-cancel" class="ms-btn" phx-click="cancel">Cancel</button>
            </div>
          <% _ -> %>
            <div class="ms-card" id="fake-checkout-invalid"><h1 class="ms-card__title">Checkout link expired</h1></div>
        <% end %>
      </div></main></div>
      """
    end
  end
end
```
Router: add this **before** the Beacon catch-all:
```elixir
  # Fake Stripe Checkout (dev/test only — never compiled in prod).
  if Application.compile_env(:music_studio, :fake_payments, false) do
    scope "/", MusicStudioWeb do
      pipe_through :browser
      live "/fake-checkout/:token", FakeCheckoutLive
    end
  end
```
Re-submitting returns `{:ok, :already_fulfilled}`, which matches `{:ok, _}`. That is why the test expects exactly one payment.
- [ ] **Step 6: Configure it.**
  - `config/config.exs`: `config :music_studio, :payments, provider: MusicStudio.Billing.Stripe, card_payments_enabled: false`.
  - `config/dev.exs`: `config :music_studio, fake_payments: true` and `config :music_studio, :payments, provider: MusicStudio.Billing.FakeProvider, card_payments_enabled: true`.
  - `config/test.exs`: `config :music_studio, fake_payments: true` and `config :music_studio, :payments, provider: MusicStudio.Billing.Stripe, card_payments_enabled: true`. Existing pay-page tests keep using the Req.Test Stripe stub.
  - `config/runtime.exs`, inside the prod block, next to `:stripe`:
```elixir
  # Card payments stay off until the Stripe account is activated with live keys.
  config :music_studio, :payments,
    provider: MusicStudio.Billing.Stripe,
    card_payments_enabled: System.get_env("CARD_PAYMENTS_ENABLED") == "true"
```
- [ ] **Step 7: Update `InvoicePayLive`.**
  - Replace `Stripe.create_checkout_session(invoice, opts)` with `Payments.provider().create_checkout_session(invoice, opts)`. Alias `MusicStudio.Billing.Payments`, and drop the `Stripe` alias if it's unused.
  - Assign `card_payments: Payments.card_payments_enabled?()` and `payable: invoice && invoice.status in [:open, :overdue]` in `mount`.
  - Render `#pay-now` only when `@card_payments and @payable`.
  - When `@payable and not @card_payments`, render:
```heex
            <div class="ms-card" id="pay-by-etransfer">
              <h2 class="ms-card__title">Pay by Interac e-Transfer</h2>
              <p class="ms-note">
                Send {money(@invoice.total_cents, @invoice.currency)} to
                <strong>{MusicStudio.Scheduling.studio_identity().email}</strong>, with this
                invoice's reference in the message.
              </p>
            </div>
```
  - Change the `:success` copy to "Your payment is being confirmed. You can close this page." (Receipts are no longer emailed automatically.)
  - Remove "with Stripe Tax" from the moduledoc.
- [ ] **Step 8: Run the tests.** Run the three test files from Step 2, then `mise exec -- mix test`. Expected: all pass, including the existing Stripe and webhook tests.
- [ ] **Step 9: Check it in the browser.**
  1. Seed an open invoice in dev: `mise exec -- mix run -e 'MusicStudio.Billing.create_invoice(%{status: :open, currency: "CAD", subtotal_cents: 7000, total_cents: 7000}) |> IO.inspect'`.
  2. Open `http://localhost:4000/invoices/<id>/pay` and click Pay.
  3. On the fake page, click Simulate success.
  4. Expect the success page, and the invoice `:paid` in `psql`.
- [ ] **Step 10: Commit** with subject "Mock card checkout behind a payment-provider seam" (why: the Stripe account isn't activated, so dev/test exercise the real fulfillment path through a fake, and prod hides card payment until it's switched on).

### Task 5: Fulfillment guards that need no ledger

**Files:**
- Modify: `lib/music_studio/billing/checkout.ex`, `lib/music_studio/billing/stripe.ex` (`checkout_params/2` charges `total_cents`), `lib/music_studio_web/controllers/stripe_webhook_controller.ex` (`@permanent_errors` gains the new reasons), `test/music_studio/billing/checkout_test.exs`, `test/music_studio/billing/stripe_test.exs`

**Interfaces:** `Checkout.fulfill_session/1` now also returns `{:error, :not_paid | :currency_mismatch | :livemode_mismatch | :invoice_not_payable}`. All four are permanent: the webhook acks them with 200 and logs.

- [ ] **Step 1: Write the failing tests.** Add to `checkout_test.exs`, reusing its existing `session/1` fixture helper and invoice setup:
```elixir
  for {field, value, reason} <- [
        {"payment_status", "unpaid", :not_paid},
        {"currency", "usd", :currency_mismatch},
        {"livemode", true, :livemode_mismatch}
      ] do
    test "refuses a session with #{field}=#{inspect(value)}", %{invoice: invoice} do
      s = invoice |> session() |> Map.put(unquote(field), unquote(value))
      assert {:error, unquote(reason)} = Checkout.fulfill_session(s)
      assert Repo.aggregate(Payment, :count) == 0
    end
  end

  test "refuses to fulfill a draft or void invoice" do
    for status <- [:draft, :void] do
      {:ok, inv} = Billing.create_invoice(%{status: status, currency: "CAD", subtotal_cents: 100, total_cents: 100})
      assert {:error, :invoice_not_payable} = Checkout.fulfill_session(session(inv))
    end
  end
```
In `stripe_test.exs`, add `test "checkout charges the invoice total"`, asserting the form has `unit_amount` = `total_cents` for an invoice with `subtotal_cents: 6000, tax_cents: 0, total_cents: 6000`, then a second case where subtotal ≠ total. Use the existing Req.Test stub pattern in that file that captures the form body.

**Fixture changes:** if the existing `session/1` fixture lacks `"payment_status" => "paid"`, `"livemode" => false` or `"currency" => "cad"`, add them so the happy path still passes. If it creates `:draft` invoices, switch it to `:open`.
- [ ] **Step 2: Run it to confirm it fails.** `mise exec -- mix test test/music_studio/billing`. Expected: the new cases fail.
- [ ] **Step 3: Add the guards** in `checkout.ex` `do_fulfill/2`. Validate before opening the Multi:
```elixir
  defp validate_session(session) do
    cond do
      session["payment_status"] != "paid" -> {:error, :not_paid}
      session["livemode"] != live_key?() -> {:error, :livemode_mismatch}
      true -> :ok
    end
  end

  defp live_key? do
    key = Application.get_env(:music_studio, :stripe, [])[:secret_key] || ""
    String.starts_with?(key, "sk_live_")
  end
```
Call it first: `with :ok <- validate_session(session) do … end` around the existing Multi. Then add a Multi step right after `:invoice`, which needs both the invoice and the session:
```elixir
        |> Multi.run(:payable, fn _repo, %{invoice: invoice} -> check_payable(invoice, session) end)
```
```elixir
  defp check_payable(invoice, session) do
    cond do
      invoice.status not in [:open, :overdue] -> {:error, :invoice_not_payable}
      String.downcase(invoice.currency) != String.downcase(session["currency"] || "") -> {:error, :currency_mismatch}
      true -> {:ok, :payable}
    end
  end
```
Make `handle_result/2` map `{:error, :payable, reason, _}` to `{:error, reason}`, the same way it maps the `:invoice` step's errors today. Add the four atoms to the webhook controller's `@permanent_errors`.
- [ ] **Step 4: Charge the total.** In `stripe.ex` `checkout_params/2`, change `invoice.subtotal_cents` to `invoice.total_cents`.
- [ ] **Step 5: Run the tests.** `mise exec -- mix test`. Expected: all pass.
- [ ] **Step 6: Commit** with subject "Refuse unpaid, mismatched or unpayable Checkout sessions".

### Task 6: Docs, gate, PR

**Files:**
- Modify: `CHANGELOG.md` (Unreleased), `docs/runbook.md` (Stripe section: test keys, how to enable card payments, the fake checkout in dev; a new Oban section), `AGENTS.md` (mention `/admin`, Oban, and the Fake provider)
- (The spec amendments, the roadmap and this plan were committed before Task 1.)

- [ ] **Step 1: Write the CHANGELOG lines.** Under Unreleased:
  - "Background jobs via Oban (no jobs scheduled yet)."
  - "Append-only audit log table."
  - "`/admin` area behind the admin login."
  - "Card checkout mocked in dev; in production the pay page shows e-transfer instructions until Stripe is activated."
  - "Stricter Stripe fulfillment checks."
- [ ] **Step 2: Run the gate.** `mise exec -- mix precommit`. Expected: exit 0. Fix anything credo or sobelow flags in the new files.
- [ ] **Step 3: Commit the docs** through the jj workspace.
- [ ] **Step 4: Push and open the PR.**
  - Push `billing-bookkeeping` (`gh auth switch --user tchalcraft` first, per lessons).
  - Open the PR with the `core:pull-requests` skill. The body ends with "This pull request and its description were written by Isaac."
  - **Pause for the owner** before merging and deploying. Deploys are manual (auto-deploy is off).
- [ ] **Step 5: Verify after deploy.** Once the owner says go:
  1. Render deploy is live.
  2. Run `psql` against Supabase with `\dt oban_jobs audit_events`.
  3. `/admin` returns 401 without credentials and 200 with them.
  4. The pay page for any open invoice shows e-transfer instructions.
  5. Supabase connection count during the deploy stays under the session cap.
  6. Bump the Tristan submodule pointer.

## Self-review
- **Spec coverage, Phase 1:**
  - Oban and its config → Task 1.
  - Audit invariant 3 → Task 2.
  - Admin shell and actor → Task 3.
  - Stripe mock (new) → Task 4.
  - Stripe hardening, except amount due (ledger) → Task 5.
  - Webhook inbox → Phase 7, by the amendment.
  - Receipt preferences → Phases 2 and 5, by the amendment.
- **Type consistency:** `Payments.provider/0`, `FakeProvider.session_for/1`, `Audit.record/3`, `Audit.record!/1` and `current_actor` are named identically wherever they're used.
- **Open assumption for the owner:** invoices are still emailed when issued. Only receipts and statements follow the delivery preference.
