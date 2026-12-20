defmodule MusicStudioWeb.Router do
  use MusicStudioWeb, :router
  use Beacon.Router
  use Beacon.LiveAdmin.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {MusicStudioWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :beacon do
    plug Beacon.Plug
  end

  # /cms can edit code Beacon compiles at runtime — never serve it unauthenticated.
  pipeline :beacon_admin do
    plug MusicStudioWeb.Plugs.AdminAuth
    plug Beacon.LiveAdmin.Plug
  end

  pipeline :admin do
    plug MusicStudioWeb.Plugs.AdminAuth
  end

  # The hand-built marketing page currently owns the exact "/" route. The Beacon
  # site is mounted below as a catch-all, so it serves every other path; when we
  # port the marketing content into Beacon we can drop this and let Beacon own "/".
  scope "/", MusicStudioWeb do
    pipe_through :browser

    # The root layout only re-renders on a full page load, so the Google tag (rendered
    # there for LiveViews that call Tracking.enable/1) would survive live navigation
    # onto a private page. Separate live_sessions force a full load across the boundary.
    # Only public pages whose URL carries no token or id belong in :public_tracked.
    live_session :public_tracked do
      live "/", HomeLive
      live "/piano-lessons", PianoLessonsLive
      live "/book", BookingLive
    end

    live_session :private do
      live "/book/manage/:token", BookingManageLive

      # Pay an invoice via Stripe Checkout. The id is an unguessable UUIDv7 (no auth yet).
      live "/invoices/:id/pay", InvoicePayLive, :show
      live "/invoices/:id/pay/success", InvoicePayLive, :success
      live "/invoices/:id/pay/cancel", InvoicePayLive, :cancel
    end
  end

  # Stripe webhooks. No CSRF/session (the :api pipeline), signature-verified in the
  # controller. Declared before the Beacon site catch-all so it isn't shadowed.
  scope "/webhooks", MusicStudioWeb do
    pipe_through :api

    post "/stripe", StripeWebhookController, :handle
  end

  # Sitemap for the hand-built pages. Beacon's /sitemap.xml only lists CMS pages, so this
  # one is separate. No pipeline: it needs no session, CSRF or layout. Before the Beacon
  # catch-all so it isn't shadowed.
  scope "/", MusicStudioWeb do
    get "/sitemap-pages.xml", SitemapController, :pages
  end

  # Fake Stripe Checkout (dev/test only — never compiled in prod).
  if Application.compile_env(:music_studio, :fake_payments, false) do
    scope "/", MusicStudioWeb do
      pipe_through :browser
      live "/fake-checkout/:token", FakeCheckoutLive
    end
  end

  # Enable LiveDashboard and Swoosh mailbox preview in development.
  # Declared before the Beacon site catch-all so they aren't shadowed.
  if Application.compile_env(:music_studio, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: MusicStudioWeb.Telemetry
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end

  # Studio admin (billing, attendance, payments). Basic auth; LiveView joins re-checked.
  scope "/admin", MusicStudioWeb.Admin do
    pipe_through [:browser, :admin]

    live_session :admin,
      on_mount: [
        MusicStudioWeb.Plugs.OriginGuard,
        {MusicStudioWeb.Plugs.AdminAuth, :require_admin}
      ] do
      live "/", DashboardLive, :index
    end
  end

  # Beacon LiveAdmin — content management UI. Before the site catch-all.
  scope "/" do
    pipe_through [:browser, :beacon_admin]

    beacon_live_admin "/cms",
      on_mount: [
        MusicStudioWeb.Plugs.OriginGuard,
        {MusicStudioWeb.Plugs.AdminAuth, :require_admin}
      ]
  end

  # Beacon public site — CMS-managed pages, backed by MusicStudio.Repo (the app DB).
  # A catch-all, so it MUST be last. Serves every path except the ones declared above.
  scope "/", MusicStudioWeb do
    pipe_through [:browser, :beacon]

    beacon_site "/", site: :music_studio, on_mount: [MusicStudioWeb.Plugs.OriginGuard]
  end
end
