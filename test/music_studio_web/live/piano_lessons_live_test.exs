defmodule MusicStudioWeb.PianoLessonsLiveTest do
  use MusicStudioWeb.ConnCase

  import Phoenix.LiveViewTest

  alias MusicStudio.Catalog

  setup do
    for {minutes, cents} <- [{60, 7000}, {45, 5000}, {30, 3500}] do
      {:ok, _} =
        Catalog.create_offering(%{
          name: "#{minutes}",
          duration_minutes: minutes,
          price_cents: cents,
          active: true
        })
    end

    :ok
  end

  test "renders the heading, title, description and credentials", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/piano-lessons")

    assert has_element?(view, "h1", "Piano lessons in White Rock")
    assert page_title(view) =~ "Piano Lessons in White Rock"
    assert html =~ ~s(name="description" content="Piano lessons in White Rock)
    assert html =~ "Capilano University"
    assert html =~ "beginners"
    assert html =~ "Parents of young students"
  end

  test "footer shows the studio location and street address", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/piano-lessons")
    assert html =~ "White Rock, BC"
    assert html =~ "14826 Thrift Avenue"
  end

  test "other pages keep the site-wide meta description", %{conn: conn} do
    {:ok, _view, html} = live(conn, ~p"/")
    assert html =~ ~s(name="description" content="In-person voice, piano, and guitar)
  end

  test "shows the starting rate and per-length rates from the catalog", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/piano-lessons")

    rates = view |> element("#rates") |> render()

    assert rates =~ "from $35"
    assert rates =~ "60 minutes"
    assert rates =~ "$70"
    assert rates =~ "$50"
  end

  test "the starting rate follows catalog changes", %{conn: conn} do
    [offering] = Enum.filter(Catalog.list_offerings(), &(&1.duration_minutes == 30))
    {:ok, _} = Catalog.update_offering(offering, %{price_cents: 3000})

    {:ok, _view, html} = live(conn, ~p"/piano-lessons")
    assert html =~ "from $30"
  end

  test "the CTA enters booking with piano selected, plus a question link", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/piano-lessons")

    assert has_element?(view, ~s(a[href="/book?instrument=piano"]), "Book a piano lesson")
    assert has_element?(view, ~s(a[href="/#contact"]), "Ask Tristan")
  end
end
