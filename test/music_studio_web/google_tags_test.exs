defmodule MusicStudioWeb.GoogleTagsTest do
  # Mutates app env (:google_tags), so not async.
  use MusicStudioWeb.ConnCase, async: false

  defp put_tags(value) do
    original = Application.get_env(:music_studio, :google_tags)
    Application.put_env(:music_studio, :google_tags, value)
    on_exit(fn -> Application.put_env(:music_studio, :google_tags, original) end)
  end

  test "no Google script renders by default", %{conn: conn} do
    html = conn |> get(~p"/") |> html_response(200)

    refute html =~ "googletagmanager.com"
    refute html =~ "gtag("
    refute html =~ "data-ads-booking-label"
  end

  test "the tag renders when GA4 and Ads are configured", %{conn: conn} do
    put_tags(
      ga4_id: "G-TEST123",
      ads_id: "AW-111",
      ads_booking_label: "bookLabel",
      ads_enquiry_label: "enqLabel"
    )

    html = conn |> get(~p"/") |> html_response(200)

    assert html =~ "https://www.googletagmanager.com/gtag/js?id=G-TEST123"
    page = "send_page_view: false, page_location: pageLocation, page_path: location.pathname"
    assert html =~ "gtag('config', \"G-TEST123\", {#{page}});"
    # The Ads config must not send its own page_view too (tracking.js sends them).
    assert html =~ "gtag('config', \"AW-111\", {#{page}});"
    assert html =~ ~s(data-ads-id="AW-111")
    assert html =~ ~s(data-ads-booking-label="bookLabel")
    assert html =~ ~s(data-ads-enquiry-label="enqLabel")
  end

  test "the tag renders with only the Ads id", %{conn: conn} do
    put_tags(ads_id: "AW-111")
    html = conn |> get(~p"/") |> html_response(200)

    assert html =~ "gtag/js?id=AW-111"
    refute html =~ "gtag('config', \"G-"
  end

  describe "opt-in rendering" do
    setup do
      put_tags(ga4_id: "G-TEST123", ads_id: "AW-111", ads_booking_label: "bookLabel")
    end

    test "the home and booking pages render the tag", %{conn: conn} do
      for path <- ["/", "/book"] do
        html = conn |> get(path) |> html_response(200)
        assert html =~ "googletagmanager.com", "expected the tag on #{path}"
        assert html =~ "page_location: pageLocation"
      end
    end

    test "page_location keeps only the campaign params, without the hash", %{conn: conn} do
      html = conn |> get(~p"/") |> html_response(200)

      keep =
        ~s(var keep = ["gclid","gbraid","wbraid","utm_source","utm_medium","utm_campaign",) <>
          ~s("utm_term","utm_content"])

      assert html =~ keep
      assert html =~ "new URLSearchParams(location.search).forEach("

      assert html =~
               "var pageLocation = location.origin + location.pathname + (query ? '?' + query : '');"

      refute html =~ "location.hash"
      refute html =~ "location.href"
    end

    test "tracking.js redacts with the same campaign-param allowlist" do
      js = File.read!("assets/js/tracking.js")
      [_, list] = Regex.run(~r/const CAMPAIGN_PARAMS = \[(.*?)\]/s, js)

      assert Regex.scan(~r/"([a-z_]+)"/, list, capture: :all_but_first) |> List.flatten() ==
               MusicStudioWeb.Tracking.campaign_params()
    end

    test "the piano lessons landing page renders the tag", %{conn: conn} do
      html = conn |> get(~p"/piano-lessons") |> html_response(200)
      assert html =~ "googletagmanager"
    end

    test "an invoice pay page renders no Google script or tag meta", %{conn: conn} do
      {:ok, invoice} =
        MusicStudio.Billing.create_invoice(%{
          status: :open,
          currency: "CAD",
          subtotal_cents: 6000,
          total_cents: 6000,
          issued_on: Date.utc_today()
        })

      for suffix <- ["", "/success?session_id=cs_secret", "/cancel"] do
        html = conn |> get("/invoices/#{invoice.id}/pay#{suffix}") |> html_response(200)
        refute html =~ "googletagmanager", "tag leaked onto pay#{suffix}"
        refute html =~ "gtag("
        refute html =~ "google-tags"
      end
    end

    test "pages that never opted in (the /cms gate) render no tag", %{conn: conn} do
      html = conn |> get(~p"/cms") |> response(401)
      refute html =~ "googletagmanager"
    end
  end
end
