defmodule MusicStudioWeb.HomeLiveTest do
  use MusicStudioWeb.ConnCase

  import Phoenix.LiveViewTest

  alias MusicStudio.Leads

  test "renders the marketing sections and rates", %{conn: conn} do
    {:ok, _lv, html} = live(conn, ~p"/")

    assert html =~ "Music lessons for every age and stage."
    assert html =~ "Lessons &amp; Rates"
    assert html =~ "$70"
    assert html =~ "Payment by cash or e-transfer."
  end

  test "the homepage links to the booking page", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/")

    assert html =~ "Book a session"
    assert html =~ "Book a lesson online"
    assert has_element?(view, ~s(a[href="/book"]))
  end

  test "the piano card links to booking with piano and to the piano page", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert has_element?(view, "#piano")
    assert has_element?(view, ~s(#piano a[href="/book?instrument=piano"]), "Book a piano lesson")
    assert has_element?(view, ~s(#piano a[href="/piano-lessons"]), "More about piano lessons")
  end

  test "a valid inquiry persists a lead and shows confirmation", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/")

    html =
      lv
      |> form("form",
        lead: %{
          name: "Sam Learner",
          email: "sam@example.com",
          instrument: "piano",
          message: "Weekly lessons"
        }
      )
      |> render_submit()

    assert html =~ "your inquiry has been sent"
    assert_push_event(lv, "track", %{event: "enquiry_submitted", params: %{instrument: "piano"}})

    assert [%Leads.Lead{name: "Sam Learner", email: "sam@example.com", instrument: "piano"}] =
             Leads.list_leads()
  end

  test "a valid inquiry tracks the instrument only, no contact details", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/")

    lv
    |> form("form",
      lead: %{name: "Sam Learner", email: "sam@example.com", instrument: "piano", message: "Hi"}
    )
    |> render_submit()

    assert_push_event(lv, "track", %{params: params})
    assert params == %{instrument: "piano"}
  end

  test "an invalid inquiry shows errors and persists nothing", %{conn: conn} do
    {:ok, lv, _html} = live(conn, ~p"/")

    html =
      lv
      |> form("form", lead: %{name: "", email: "not-an-email", instrument: ""})
      |> render_submit()

    assert html =~ "must be a valid email"
    assert Leads.list_leads() == []
    refute_push_event(lv, "track", _, 50)
  end

  test "the page includes meta tags for SEO", %{conn: conn} do
    {:ok, _lv, html} = live(conn, ~p"/")

    assert html =~ "name=\"description\""
    assert html =~ "property=\"og:title\""
    assert html =~ "property=\"og:description\""
    assert html =~ "property=\"og:type\""
    assert html =~ "name=\"twitter:card\" content=\"summary_large_image\""
    assert html =~ "type=\"application/ld+json\""
    assert html =~ "@context"
    assert html =~ "MusicSchool"
  end

  describe "location cue" do
    test "shows the address, a Google Maps link and an embedded map", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/")

      assert has_element?(view, "address", "14826 Thrift Avenue")

      encoded = URI.encode_www_form("14826 Thrift Avenue, White Rock, BC, Canada")

      assert has_element?(
               view,
               ~s(a[href="https://www.google.com/maps/search/?api=1&query=#{encoded}"][target="_blank"][rel="noopener"]),
               "Open in Google Maps"
             )

      assert has_element?(
               view,
               ~s(iframe[src="https://maps.google.com/maps?q=#{encoded}&output=embed"][loading="lazy"][title="Map showing the studio location"][referrerpolicy="strict-origin-when-cross-origin"])
             )

      refute html =~ ~r/tel:/
    end

    test "the footer names White Rock, not Greater Vancouver", %{conn: conn} do
      {:ok, view, html} = live(conn, ~p"/")

      assert has_element?(view, "footer", "Music lessons in White Rock, BC")
      assert has_element?(view, "footer", "14826 Thrift Avenue")

      email = MusicStudio.Scheduling.studio_identity().email
      assert has_element?(view, ~s(footer a#footer-email[href="mailto:#{email}"]), email)
      refute html =~ "Greater"
    end

    test "the JSON-LD carries a PostalAddress", %{conn: conn} do
      html = conn |> get(~p"/") |> html_response(200)

      [json] =
        Regex.run(~r{<script[^>]*ld\+json[^>]*>(.*?)</script>}s, html, capture: :all_but_first)

      address = json |> Jason.decode!() |> Map.fetch!("address")

      assert address == %{
               "@type" => "PostalAddress",
               "streetAddress" => "14826 Thrift Avenue",
               "addressLocality" => "White Rock",
               "addressRegion" => "BC",
               "addressCountry" => "CA"
             }
    end
  end
end
