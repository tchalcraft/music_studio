defmodule MusicStudioWeb.BookingLiveTest do
  use MusicStudioWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  import MusicStudio.SchedulingStubs

  alias MusicStudio.Catalog

  # First availability block is far in the future so it clears the 24h min-notice window.
  # 3:00–5:00 PM PT on 2027-01-05 (UTC-08:00) → 60-min/30-grid slots at 23:00, 23:30, 00:00Z.
  @first_slot_iso "2027-01-05T23:00:00Z"

  defp stub_far_future do
    stub_google(fn conn ->
      case conn.method do
        "GET" ->
          Req.Test.json(conn, %{
            "items" => [
              %{
                "start" => %{"dateTime" => "2027-01-05T15:00:00-08:00"},
                "end" => %{"dateTime" => "2027-01-05T17:00:00-08:00"}
              }
            ]
          })

        _ ->
          Req.Test.json(conn, %{"id" => "evt-test"})
      end
    end)
  end

  setup do
    service_account_config()

    {:ok, _} = Catalog.create_teacher(%{name: "Tristan", email: "t@example.com", active: true})
    {:ok, _} = Catalog.create_instrument(%{name: "Piano", slug: "piano", active: true})

    {:ok, _} =
      Catalog.create_offering(%{
        name: "60",
        duration_minutes: 60,
        price_cents: 7000,
        active: true
      })

    :ok
  end

  test "renders the instrument + duration picker", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/book")
    assert html =~ "Book a lesson"
    assert html =~ "Piano"
  end

  test "?instrument=piano preselects piano", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/book?instrument=piano")
    assert has_element?(view, ~s(button[aria-pressed]), "Piano")
    assert has_element?(view, ~s([aria-current="step"]), "Lesson")
  end

  test "an unknown ?instrument is ignored", %{conn: conn} do
    {:ok, view, html} = live(conn, "/book?instrument=bogus")
    assert html =~ "Book a lesson"
    refute has_element?(view, ~s(button[aria-pressed]))
  end

  test "the step bar shows all four steps with Lesson current on mount", %{conn: conn} do
    {:ok, view, html} = live(conn, "/book")
    assert html =~ "Schedule"
    assert html =~ "Your details"
    assert html =~ "Confirmed"
    assert has_element?(view, ~s([aria-current="step"]), "Lesson")
  end

  test "choosing instrument + duration advances to the Schedule step", %{conn: conn} do
    stub_far_future()
    {:ok, view, _} = live(conn, "/book")

    html =
      render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})

    assert html =~ "Available times"
    assert has_element?(view, ~s([aria-current="step"]), "Schedule")
  end

  test "picking a slot advances to Your details", %{conn: conn} do
    stub_far_future()
    {:ok, view, _} = live(conn, "/book")
    render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})

    html = render_click(view, "pick_slot", %{"start" => @first_slot_iso})
    assert html =~ "Your name"
    assert has_element?(view, ~s([aria-current="step"]), "Your details")
  end

  test "completing the flow shows the Confirmed step", %{conn: conn} do
    stub_far_future()
    {:ok, view, _} = live(conn, "/book")
    render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})
    render_click(view, "pick_slot", %{"start" => @first_slot_iso})

    html =
      render_submit(view, "book", %{
        "booking" => %{"name" => "Sam Lee", "email" => "sam@example.com", "phone" => ""}
      })

    assert html =~ "booked!"
    assert has_element?(view, ~s([aria-current="step"]), "Confirmed")
  end

  test "a rejected Turnstile token blocks the booking", %{conn: conn} do
    original = Application.get_env(:music_studio, :turnstile)

    Application.put_env(:music_studio, :turnstile,
      site_key: "site-key",
      secret_key: "secret-key",
      req_options: [plug: {Req.Test, MusicStudio.Turnstile}]
    )

    on_exit(fn -> Application.put_env(:music_studio, :turnstile, original) end)

    stub_far_future()
    {:ok, view, _} = live(conn, "/book")
    render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})
    html = render_click(view, "pick_slot", %{"start" => @first_slot_iso})
    assert html =~ ~s(id="booking-turnstile")

    Req.Test.stub(MusicStudio.Turnstile, &Req.Test.json(&1, %{"success" => false}))
    Req.Test.allow(MusicStudio.Turnstile, self(), view.pid)

    html =
      render_submit(view, "book", %{
        "booking" => %{"name" => "Sam Lee", "email" => "sam@example.com", "phone" => ""},
        "cf-turnstile-response" => "bad-token"
      })

    assert html =~ "quick security check"
    refute html =~ "booked!"
    assert has_element?(view, ~s([aria-current="step"]), "Your details")
  end

  test "Back from details returns to Schedule and keeps entered details", %{conn: conn} do
    stub_far_future()
    {:ok, view, _} = live(conn, "/book")
    render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})
    render_click(view, "pick_slot", %{"start" => @first_slot_iso})

    render_change(view, "validate_details", %{
      "booking" => %{"name" => "Sam Lee", "email" => "", "phone" => ""}
    })

    render_click(view, "back", %{"to" => "schedule"})
    assert has_element?(view, ~s([aria-current="step"]), "Schedule")

    html = render_click(view, "pick_slot", %{"start" => @first_slot_iso})
    assert html =~ ~s(value="Sam Lee")
  end

  test "the step bar uses the branded ms- classes", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/book")
    assert html =~ ~s(class="ms-stepbar")
    assert html =~ "ms-step"
  end

  test "the lesson step uses selectable boxes, not dropdowns", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/book")
    assert html =~ ~s(phx-click="pick_instrument")
    assert html =~ ~s(phx-click="pick_duration")
    refute html =~ ~s(name="instrument_slug")
  end

  test "pick instrument + duration, then Continue advances to Schedule", %{conn: conn} do
    target = Date.add(Date.utc_today(), 10)
    stub_on_day(target)
    {:ok, view, _} = live(conn, "/book")

    render_click(view, "pick_instrument", %{"slug" => "piano"})
    html = render_click(view, "pick_duration", %{"minutes" => "60"})

    # Picking the boxes records the choice but does NOT auto-advance — the visitor
    # continues explicitly.
    refute html =~ "Available times"

    html = render_click(view, "to_schedule", %{})

    assert html =~ "Available times"
    assert has_element?(view, ~s([aria-current="step"]), "Schedule")
  end

  test "schedule shows the picked lesson, and Back keeps the selection with Continue", %{
    conn: conn
  } do
    target = Date.add(Date.utc_today(), 10)
    stub_on_day(target)
    {:ok, view, _} = live(conn, "/book")

    render_click(view, "pick_instrument", %{"slug" => "piano"})
    render_click(view, "pick_duration", %{"minutes" => "60"})
    html = render_click(view, "to_schedule", %{})

    # The schedule step indicates what was picked.
    assert html =~ "Piano"
    assert html =~ "60 min"

    # Going back keeps the selection (piano still pressed) and does not auto-advance.
    html = render_click(view, "back", %{"to" => "lesson"})
    refute html =~ "Available times"
    # Non-selected buttons omit aria-pressed, so its presence on the piano button means
    # the earlier selection persisted across Back.
    assert has_element?(view, ~s(button[phx-value-slug="piano"][aria-pressed]))

    # Continue is available and advances again.
    assert render_click(view, "to_schedule", %{}) =~ "Available times"
  end

  # A near-future weekday (Mon–Fri) — availability is Mon–Fri 2–9pm, so weekends are empty.
  defp weekday_target do
    today = Date.utc_today()
    n = Enum.find(2..8, fn n -> Date.day_of_week(Date.add(today, n)) in 1..5 end)
    Date.add(today, n)
  end

  # A near-future day (clears 24h notice, within the 2-month window) gets a 3–6pm PT block.
  defp stub_on_day(date) do
    d = Date.to_iso8601(date)

    stub_google(fn conn ->
      case conn.method do
        "GET" ->
          Req.Test.json(conn, %{
            "items" => [
              %{
                "start" => %{"dateTime" => d <> "T15:00:00-07:00"},
                "end" => %{"dateTime" => d <> "T18:00:00-07:00"}
              }
            ]
          })

        _ ->
          Req.Test.json(conn, %{"id" => "evt"})
      end
    end)
  end

  test "single booking shows a month calendar grid for the available month", %{conn: conn} do
    target = weekday_target()
    stub_on_day(target)
    {:ok, view, _} = live(conn, "/book")

    html =
      render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})

    assert html =~ Calendar.strftime(target, "%B %Y")
    assert html =~ "Su"

    assert has_element?(
             view,
             ~s(button[phx-click="pick_day"][phx-value-date="#{Date.to_iso8601(target)}"])
           )
  end

  test "clicking an available day reveals that day's times", %{conn: conn} do
    target = weekday_target()
    stub_on_day(target)
    {:ok, view, _} = live(conn, "/book")
    render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})

    html = render_click(view, "pick_day", %{"date" => Date.to_iso8601(target)})

    assert html =~ Calendar.strftime(target, "%A, %b")
    assert has_element?(view, ~s(button[phx-click="pick_slot"]))
  end

  test "recurring cadence shows the day & time picker with the terms", %{conn: conn} do
    target = Date.add(Date.utc_today(), 10)
    stub_on_day(target)
    {:ok, view, _} = live(conn, "/book")
    render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})

    html = render_change(view, "set_cadence", %{"cadence" => "weekly"})

    assert html =~ "usual day"
    assert html =~ "billed monthly"
    assert html =~ "Wednesday"
  end

  test "the month can be navigated with next/prev", %{conn: conn} do
    target = Date.add(Date.utc_today(), 10)
    stub_on_day(target)
    {:ok, view, _} = live(conn, "/book")
    render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})

    # The calendar opens on the current month; next/prev step one month at a time.
    start_month = Date.beginning_of_month(Date.utc_today())
    next = Date.add(start_month, 40) |> Date.beginning_of_month()
    html = render_click(view, "next_month", %{})
    assert html =~ Calendar.strftime(next, "%B %Y")

    html = render_click(view, "prev_month", %{})
    assert html =~ Calendar.strftime(start_month, "%B %Y")
  end

  describe "conversion tracking" do
    @allowed ~w(cadence currency instrument lesson_length_min value)a

    defp book_params,
      do: %{"booking" => %{"name" => "Sam Lee", "email" => "sam@example.com", "phone" => "604"}}

    test "a single booking pushes booking_confirmed with only allowlisted params", %{conn: conn} do
      stub_far_future()
      {:ok, view, _} = live(conn, "/book")
      render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})
      render_click(view, "pick_slot", %{"start" => @first_slot_iso})
      render_submit(view, "book", book_params())

      assert_push_event(view, "track", %{event: "booking_confirmed", params: params})

      assert params == %{
               instrument: "piano",
               lesson_length_min: 60,
               cadence: "once",
               value: 70.0,
               currency: "CAD"
             }

      assert Enum.sort(Map.keys(params)) == @allowed
      refute inspect(params) =~ "Sam"
      refute inspect(params) =~ "example.com"
      refute inspect(params) =~ "604"
    end

    test "a series pushes one booking_confirmed with its cadence", %{conn: conn} do
      stub_far_future()
      {:ok, view, _} = live(conn, "/book")
      render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})
      render_change(view, "set_cadence", %{"cadence" => "weekly"})
      render_click(view, "pick_pattern", %{"start" => @first_slot_iso})
      render_click(view, "to_details", %{})
      render_submit(view, "book", book_params())

      assert_push_event(view, "track", %{event: "booking_confirmed", params: params})
      assert params.cadence == "weekly"
      assert params.instrument == "piano"
      assert params.lesson_length_min == 60
      assert Enum.sort(Map.keys(params)) == @allowed
    end

    # set_cadence takes whatever the client sends; only a known cadence may reach Google.
    test "an unknown cadence is dropped from booking_confirmed", %{conn: conn} do
      stub_far_future()
      {:ok, view, _} = live(conn, "/book")
      render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})
      render_change(view, "set_cadence", %{"cadence" => "sam@example.com"})
      render_click(view, "pick_pattern", %{"start" => @first_slot_iso})
      render_click(view, "to_details", %{})
      render_submit(view, "book", book_params())

      assert_push_event(view, "track", %{event: "booking_confirmed", params: params})
      refute Map.has_key?(params, :cadence)
      assert Enum.sort(Map.keys(params)) == @allowed -- [:cadence]
      refute inspect(params) =~ "example.com"
    end

    test "value and currency are omitted when the offering has no price", %{conn: conn} do
      stub_far_future()
      {:ok, view, _} = live(conn, "/book")
      render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})
      render_click(view, "pick_slot", %{"start" => @first_slot_iso})

      for o <- Catalog.list_offerings(), do: Catalog.update_offering(o, %{price_cents: 0})
      render_submit(view, "book", book_params())

      assert_push_event(view, "track", %{event: "booking_confirmed", params: params})
      assert Enum.sort(Map.keys(params)) == [:cadence, :instrument, :lesson_length_min]
    end

    test "a missing name pushes nothing", %{conn: conn} do
      stub_far_future()
      {:ok, view, _} = live(conn, "/book")
      render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})
      render_click(view, "pick_slot", %{"start" => @first_slot_iso})

      render_submit(view, "book", %{"booking" => %{"name" => "", "email" => "", "phone" => ""}})
      refute_push_event(view, "track", _, 50)
    end

    test "a taken slot pushes nothing", %{conn: conn} do
      stub_google(fn conn ->
        case conn.method do
          "GET" ->
            Req.Test.json(conn, %{
              "items" => [
                %{
                  "start" => %{"dateTime" => "2027-01-05T15:00:00-08:00"},
                  "end" => %{"dateTime" => "2027-01-05T17:00:00-08:00"}
                }
              ]
            })

          _ ->
            conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => "boom"})
        end
      end)

      {:ok, view, _} = live(conn, "/book")
      render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})
      render_click(view, "pick_slot", %{"start" => @first_slot_iso})

      # Take the slot out from under the visitor with a first booking.
      {:ok, _} =
        MusicStudio.Scheduling.create_booking(%{
          instrument_slug: "piano",
          duration_minutes: 60,
          starts_at: ~U[2027-01-05 23:00:00Z],
          name: "Other",
          email: "o@example.com",
          phone: ""
        })

      render_submit(view, "book", book_params())
      refute_push_event(view, "track", _, 50)
    end

    test "a rejected Turnstile token pushes nothing", %{conn: conn} do
      original = Application.get_env(:music_studio, :turnstile)

      Application.put_env(:music_studio, :turnstile,
        site_key: "site-key",
        secret_key: "secret-key",
        req_options: [plug: {Req.Test, MusicStudio.Turnstile}]
      )

      on_exit(fn -> Application.put_env(:music_studio, :turnstile, original) end)

      stub_far_future()
      {:ok, view, _} = live(conn, "/book")
      render_change(view, "choose", %{"instrument_slug" => "piano", "duration_minutes" => "60"})
      render_click(view, "pick_slot", %{"start" => @first_slot_iso})

      Req.Test.stub(MusicStudio.Turnstile, &Req.Test.json(&1, %{"success" => false}))
      Req.Test.allow(MusicStudio.Turnstile, self(), view.pid)

      render_submit(
        view,
        "book",
        Map.put(book_params(), "cf-turnstile-response", "bad-token")
      )

      refute_push_event(view, "track", _, 50)
    end
  end
end
