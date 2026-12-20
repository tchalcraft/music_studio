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
    assert html =~ "gtag('config', \"G-TEST123\", {send_page_view: false})"
    assert html =~ "gtag('config', \"AW-111\")"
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

  test "the layout carries no user data", %{conn: conn} do
    put_tags(ga4_id: "G-TEST123", ads_id: "AW-111")

    html =
      conn
      |> init_test_session(%{"user_email" => "sam@example.com"})
      |> get(~p"/")
      |> html_response(200)

    refute html =~ "sam@example.com"
    refute html =~ "user_id"
  end
end
