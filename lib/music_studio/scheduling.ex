defmodule MusicStudio.Scheduling do
  @moduledoc """
  Online lesson booking: computes availability from the Google Availability calendar,
  books a slot as a `Teaching.Lesson` (with a prospective `Student`), writes the calendar
  event, and sends Resend confirmation/notification emails. The DB exclusion constraint is
  the hard double-booking guarantee; the Google + email work are best-effort side effects
  performed after the booking commits.
  """
  import Ecto.Query

  alias Ecto.Multi
  alias MusicStudio.{Analytics, Catalog, Repo, Teaching}
  alias MusicStudio.Scheduling.{Availability, Credentials, GoogleCalendar, Notifier, Recurrence}
  alias MusicStudio.Teaching.Enrollment
  alias MusicStudio.Teaching.Lesson

  require Logger

  @spec list_available_slots(map()) :: {:ok, [Availability.Slot.t()]} | {:error, term()}
  def list_available_slots(%{
        instrument_slug: _slug,
        duration_minutes: duration,
        from: from_date,
        to: to_date
      }) do
    # The booked/held query window must cover the full UTC span the working-hour blocks
    # occupy. Studio hours are in a local tz (America/Vancouver, behind UTC), so evening
    # slots fall on the NEXT UTC day (7pm PT = 02:00–03:00 UTC) — a naive same-date
    # 23:59:59 time_max misses those bookings and would offer already-booked evening slots
    # as free (double-booking). Pad a day on each side; Availability.compute does the
    # precise overlap check, so a wider window is always safe, just slightly more query work.
    time_min = DateTime.new!(Date.add(from_date, -1), ~T[00:00:00], "Etc/UTC")
    time_max = DateTime.new!(Date.add(to_date, 1), ~T[23:59:59], "Etc/UTC")

    slots =
      Availability.compute(%{
        # Availability is the studio's working hours (Mon–Fri 2–9pm), not a Google calendar.
        blocks: working_hour_blocks(from_date, to_date),
        booked: booked_intervals(time_min, time_max) ++ held_intervals(time_min, time_max),
        duration_minutes: duration,
        grid_minutes: cfg(:slot_grid_minutes),
        buffer_minutes: cfg(:buffer_minutes),
        min_notice_minutes: cfg(:min_notice_minutes),
        now: DateTime.utc_now()
      })

    {:ok, slots}
  end

  # One block per working day in the range, from working_start to working_end (studio tz),
  # in UTC for Availability.compute. Lessons must fit inside, so none can run past the end.
  defp working_hour_blocks(from_date, to_date) do
    tz = cfg(:studio_timezone)
    days = cfg(:working_days)
    wstart = cfg(:working_start)
    wend = cfg(:working_end)

    from_date
    |> Date.range(to_date)
    |> Enum.filter(&(Date.day_of_week(&1) in days))
    |> Enum.map(fn date ->
      %{
        starts_at: date |> DateTime.new!(wstart, tz) |> DateTime.shift_zone!("Etc/UTC"),
        ends_at: date |> DateTime.new!(wend, tz) |> DateTime.shift_zone!("Etc/UTC")
      }
    end)
  end

  @spec preview_series(map()) :: {:ok, map()} | {:error, term()}
  def preview_series(
        %{
          instrument_slug: slug,
          duration_minutes: duration,
          first_starts_at: first_starts_at,
          interval_weeks: interval_weeks
        } = params
      ) do
    tz = cfg(:studio_timezone)
    local_first = DateTime.shift_zone!(first_starts_at, tz)
    start_date = DateTime.to_date(local_first)
    time = local_first |> DateTime.to_time() |> Time.truncate(:second)
    term_end = Recurrence.term_end(start_date)
    # The series horizon: a chosen end (#16), never past the school-year term end nor before
    # the start; a nil end means "the whole school year" (unchanged behavior).
    ended_on = clamp_series_end(Map.get(params, :ends_on), start_date, term_end)

    # Compute availability ONCE across the whole horizon, then test each weekly occurrence
    # against it in memory. Previously each occurrence called list_available_slots on its
    # own (an N+1 of ~43 single-day DB queries) which made this ~14s for a full school
    # year and blocked the LiveView on every pattern-pick / start-shift.
    {:ok, slots} =
      list_available_slots(%{
        instrument_slug: slug,
        duration_minutes: duration,
        from: start_date,
        to: ended_on
      })

    available = MapSet.new(slots, &DateTime.to_unix(&1.starts_at))

    {bookable, conflicted} =
      start_date
      |> Recurrence.occurrence_dates(interval_weeks, ended_on)
      |> Enum.split_with(fn date ->
        MapSet.member?(available, DateTime.to_unix(Recurrence.occurrence_utc(date, time, tz)))
      end)

    {:ok,
     %{
       start_date: start_date,
       interval_weeks: interval_weeks,
       term_end: term_end,
       ended_on: ended_on,
       bookable: Enum.map(bookable, &Recurrence.occurrence_utc(&1, time, tz)),
       conflicted: Enum.map(conflicted, &Recurrence.occurrence_utc(&1, time, tz))
     }}
  end

  defp clamp_series_end(nil, _start_date, term_end), do: term_end

  defp clamp_series_end(%Date{} = ends_on, start_date, term_end) do
    cond do
      Date.compare(ends_on, term_end) == :gt -> term_end
      Date.compare(ends_on, start_date) == :lt -> start_date
      true -> ends_on
    end
  end

  @spec create_series(map()) :: {:ok, map()} | {:error, term()}
  def create_series(params) do
    with :ok <- validate_contact(params),
         {:ok, teacher} <- fetch_teacher(),
         {:ok, instrument} <- fetch_instrument(params.instrument_slug),
         {:ok, offering} <- fetch_offering(params.duration_minutes),
         {:ok, preview} <- preview_series(params) do
      tz = cfg(:studio_timezone)
      local_first = DateTime.shift_zone!(params.first_starts_at, tz)

      series = %{
        teacher: teacher,
        instrument: instrument,
        offering: offering,
        preview: preview,
        weekday: Date.day_of_week(DateTime.to_date(local_first)),
        time: local_first |> DateTime.to_time() |> Time.truncate(:second),
        tz: tz
      }

      case Repo.transaction(series_multi(params, series)) do
        {:ok, %{enrollment: enr} = changes} ->
          lessons = collect_lessons(changes)
          after_series(enr, lessons, series, params)
          {:ok, %{enrollment: enr, lessons: lessons, conflicted: preview.conflicted}}

        {:error, _step, %Ecto.Changeset{errors: errors}, _} ->
          booking_error(errors)

        {:error, _step, reason, _} ->
          {:error, reason}
      end
    end
  end

  defp series_multi(params, series) do
    base =
      Multi.new()
      |> Multi.run(:student, fn _repo, _ -> upsert_student(params) end)
      |> Multi.insert(:enrollment, fn %{student: student} ->
        series_enrollment_changeset(params, series, student)
      end)

    series.preview.bookable
    |> Enum.with_index()
    |> Enum.reduce(base, fn {starts_at, i}, multi ->
      Multi.insert(multi, {:lesson, i}, fn %{student: student, enrollment: enrollment} ->
        series_lesson_changeset(params, series, student, enrollment, starts_at)
      end)
    end)
  end

  defp series_enrollment_changeset(params, series, student) do
    Enrollment.changeset(%Enrollment{}, %{
      status: :active,
      started_on: series.preview.start_date,
      ended_on: series.preview.ended_on,
      recurrence_interval_weeks: series.preview.interval_weeks,
      recurrence_weekday: series.weekday,
      recurrence_time: series.time,
      recurrence_timezone: series.tz,
      booking_token: gen_token(),
      contact_email: params.email,
      teacher_id: series.teacher.id,
      student_id: student.id,
      instrument_id: series.instrument.id,
      offering_id: series.offering.id
    })
  end

  defp series_lesson_changeset(params, series, student, enrollment, starts_at) do
    ends_at = DateTime.add(starts_at, params.duration_minutes, :minute)

    Lesson.changeset(%Lesson{}, %{
      scheduled_start: DateTime.truncate(starts_at, :second),
      scheduled_end: DateTime.truncate(ends_at, :second),
      duration_minutes: params.duration_minutes,
      status: :scheduled,
      price_cents: series.offering.price_cents,
      currency: series.offering.currency,
      teacher_id: series.teacher.id,
      student_id: student.id,
      instrument_id: series.instrument.id,
      offering_id: series.offering.id,
      enrollment_id: enrollment.id,
      booking_token: gen_token()
    })
  end

  defp collect_lessons(changes) do
    changes
    |> Enum.filter(fn {k, _v} -> match?({:lesson, _}, k) end)
    |> Enum.sort_by(fn {{:lesson, i}, _v} -> i end)
    |> Enum.map(fn {_k, lesson} -> lesson end)
  end

  defp after_series(enrollment, lessons, series, params) do
    Enum.each(lessons, fn lesson ->
      side_effect(fn -> write_and_persist_event(lesson, series.instrument, params) end)
    end)

    side_effect(fn ->
      Notifier.deliver_series_emails(series_email_details(enrollment, lessons, series, params))
    end)

    side_effect(fn ->
      Analytics.record_event(%{
        verb: "series_booked",
        subject_type: "enrollment",
        subject_id: enrollment.id,
        metadata: %{
          "instrument" => params.instrument_slug,
          "interval_weeks" => series.preview.interval_weeks,
          "lessons" => length(lessons),
          "conflicted" => length(series.preview.conflicted)
        }
      })
    end)

    :ok
  end

  defp series_email_details(enrollment, lessons, series, params) do
    %{
      visitor_name: params.name,
      visitor_email: params.email,
      instrument: String.downcase(series.instrument.name),
      interval_weeks: series.preview.interval_weeks,
      lesson_starts: Enum.map(lessons, & &1.scheduled_start),
      conflicted: series.preview.conflicted,
      manage_url: MusicStudioWeb.Endpoint.url() <> "/book/manage/" <> enrollment.booking_token,
      timezone: series.tz
    }
  end

  @spec create_booking(map()) :: {:ok, Lesson.t()} | {:error, term()}
  def create_booking(params) do
    with :ok <- validate_contact(params),
         {:ok, teacher} <- fetch_teacher(),
         {:ok, instrument} <- fetch_instrument(params.instrument_slug),
         {:ok, offering} <- fetch_offering(params.duration_minutes) do
      ends_at = DateTime.add(params.starts_at, params.duration_minutes, :minute)

      multi =
        Multi.new()
        |> Multi.run(:student, fn _repo, _ -> upsert_student(params) end)
        |> Multi.insert(:lesson, fn %{student: student} ->
          Lesson.changeset(%Lesson{}, %{
            scheduled_start: DateTime.truncate(params.starts_at, :second),
            scheduled_end: DateTime.truncate(ends_at, :second),
            duration_minutes: params.duration_minutes,
            status: :scheduled,
            price_cents: offering.price_cents,
            currency: offering.currency,
            teacher_id: teacher.id,
            student_id: student.id,
            instrument_id: instrument.id,
            offering_id: offering.id,
            booking_token: gen_token()
          })
        end)

      case Repo.transaction(multi) do
        {:ok, %{lesson: lesson}} ->
          {:ok, after_booking(lesson, teacher, instrument, params, ends_at)}

        {:error, :lesson, %Ecto.Changeset{errors: errors}, _} ->
          booking_error(errors)

        {:error, _step, reason, _} ->
          {:error, reason}
      end
    end
  end

  @spec cancel_booking(String.t()) :: {:ok, Lesson.t()} | {:error, term()}
  def cancel_booking(token) do
    case get_lesson_by_token(token) do
      nil -> {:error, :not_found}
      lesson -> do_cancel(lesson)
    end
  end

  defp do_cancel(lesson) do
    {:ok, cancelled} = cancel_lesson_record(lesson)
    side_effect(fn -> Notifier.deliver_cancellation(lesson_email_details(lesson)) end)

    side_effect(fn ->
      Analytics.record_event(%{
        verb: "lesson_cancelled",
        subject_type: "lesson",
        subject_id: cancelled.id,
        metadata: %{"instrument" => cancelled.instrument_id}
      })
    end)

    {:ok, cancelled}
  end

  # Cancels one lesson's DB row + Google event, WITHOUT emailing. Touches no associations,
  # so it is safe on non-preloaded lessons (used for bulk series cancel/pause, which send at
  # most a single series-level message rather than one email per lesson).
  defp cancel_lesson_record(lesson) do
    {:ok, cancelled} =
      lesson
      |> Lesson.changeset(%{status: :cancelled, deleted_at: DateTime.utc_now()})
      |> Repo.update()

    delete_event(cancelled)
    {:ok, cancelled}
  end

  @spec reschedule_booking(String.t(), DateTime.t()) :: {:ok, Lesson.t()} | {:error, term()}
  def reschedule_booking(token, new_starts_at) do
    case get_lesson_by_token(token) do
      nil -> {:error, :not_found}
      lesson -> do_reschedule(lesson, new_starts_at)
    end
  end

  defp do_reschedule(lesson, new_starts_at) do
    new_end = DateTime.add(new_starts_at, lesson.duration_minutes, :minute)

    changeset =
      Lesson.changeset(lesson, %{
        scheduled_start: DateTime.truncate(new_starts_at, :second),
        scheduled_end: DateTime.truncate(new_end, :second)
      })

    case Repo.update(changeset) do
      {:ok, updated} ->
        update_event(updated, new_starts_at, new_end)

        side_effect(fn ->
          Notifier.deliver_reschedule(
            lesson_email_details(%{
              lesson
              | scheduled_start: updated.scheduled_start,
                scheduled_end: updated.scheduled_end
            })
          )
        end)

        side_effect(fn ->
          Analytics.record_event(%{
            verb: "lesson_rescheduled",
            subject_type: "lesson",
            subject_id: updated.id,
            metadata: %{
              "instrument" => updated.instrument_id,
              "new_start" => DateTime.to_iso8601(updated.scheduled_start)
            }
          })
        end)

        {:ok, updated}

      {:error, %Ecto.Changeset{errors: errors}} ->
        booking_error(errors)
    end
  end

  defp delete_event(%{google_event_id: nil}), do: :ok

  defp delete_event(lesson) do
    side_effect(fn -> GoogleCalendar.delete_event(target_calendar(), lesson.google_event_id) end)
  end

  defp update_event(%{google_event_id: nil}, _new_starts_at, _new_end), do: :ok

  defp update_event(lesson, new_starts_at, new_end) do
    instrument_name =
      case lesson.instrument do
        %{name: name} -> "#{String.capitalize(name)} lesson"
        _ -> "Lesson"
      end

    side_effect(fn ->
      GoogleCalendar.update_event(target_calendar(), lesson.google_event_id, %{
        summary: instrument_name,
        description: "Rescheduled",
        location: studio_identity().address,
        starts_at: new_starts_at,
        ends_at: new_end,
        timezone: cfg(:studio_timezone)
      })
    end)
  end

  @spec get_lesson_by_token(String.t()) :: Lesson.t() | nil
  def get_lesson_by_token(token) do
    Repo.one(
      from l in Lesson,
        where: l.booking_token == ^token,
        preload: [:student, :instrument, :teacher]
    )
  end

  @spec get_series_by_token(String.t()) :: Enrollment.t() | nil
  def get_series_by_token(token), do: Repo.get_by(Enrollment, booking_token: token)

  @spec list_series_lessons(Enrollment.t()) :: [Lesson.t()]
  def list_series_lessons(%Enrollment{id: id}) do
    Repo.all(
      from l in Lesson,
        where: l.enrollment_id == ^id and l.status == :scheduled and is_nil(l.deleted_at),
        order_by: [asc: l.scheduled_start]
    )
  end

  @spec skip_occurrence(String.t()) :: {:ok, Lesson.t()} | {:error, term()}
  def skip_occurrence(lesson_token) do
    case get_lesson_by_token(lesson_token) do
      nil -> {:error, :not_found}
      lesson -> do_cancel(lesson)
    end
  end

  @spec cancel_series(String.t()) :: {:ok, Enrollment.t()} | {:error, term()}
  def cancel_series(series_token) do
    case get_series_by_token(series_token) do
      nil ->
        {:error, :not_found}

      enrollment ->
        {:ok, cancelled} = do_cancel_series(enrollment)

        side_effect(fn ->
          Analytics.record_event(%{
            verb: "series_cancelled",
            subject_type: "enrollment",
            subject_id: cancelled.id,
            metadata: %{}
          })
        end)

        {:ok, cancelled}
    end
  end

  @pause_max 4

  @spec pause_series(String.t(), Date.t()) :: {:ok, map()} | {:error, term()}
  def pause_series(series_token, from_date) do
    case get_series_by_token(series_token) do
      nil ->
        {:error, :not_found}

      enrollment ->
        skipped =
          enrollment
          |> list_series_lessons()
          |> Enum.filter(&(Date.compare(DateTime.to_date(&1.scheduled_start), from_date) != :lt))
          |> Enum.take(@pause_max)
          |> Enum.map(fn lesson ->
            {:ok, l} = cancel_lesson_record(lesson)
            l
          end)

        side_effect(fn ->
          Analytics.record_event(%{
            verb: "series_paused",
            subject_type: "enrollment",
            subject_id: enrollment.id,
            metadata: %{"skipped_count" => length(skipped)}
          })
        end)

        {:ok, %{skipped: skipped}}
    end
  end

  defp do_cancel_series(enrollment) do
    Enum.each(list_series_lessons(enrollment), &cancel_lesson_record/1)

    enrollment
    |> Enrollment.changeset(%{status: :cancelled, deleted_at: DateTime.utc_now()})
    |> Repo.update()
  end

  @spec week_alternates(map(), Date.t()) :: {:ok, [Availability.Slot.t()]} | {:error, term()}
  def week_alternates(%{instrument_slug: slug, duration_minutes: duration}, week_of) do
    monday = Date.add(week_of, -(Date.day_of_week(week_of) - 1))

    list_available_slots(%{
      instrument_slug: slug,
      duration_minutes: duration,
      from: monday,
      to: Date.add(monday, 6)
    })
  end

  @spec add_series_lesson(String.t(), DateTime.t()) :: {:ok, Lesson.t()} | {:error, term()}
  def add_series_lesson(series_token, starts_at) do
    with %Enrollment{} = enr <- get_series_by_token(series_token),
         enr <- Repo.preload(enr, :offering),
         ends_at <- DateTime.add(starts_at, enr.offering.duration_minutes, :minute),
         {:ok, lesson} <- Repo.insert(add_series_lesson_changeset(enr, starts_at, ends_at)) do
      side_effect(fn -> add_series_event(enr, lesson, ends_at) end)
      {:ok, lesson}
    else
      nil -> {:error, :not_found}
      {:error, %Ecto.Changeset{errors: errors}} -> booking_error(errors)
    end
  end

  defp add_series_lesson_changeset(enr, starts_at, ends_at) do
    Lesson.changeset(%Lesson{}, %{
      scheduled_start: DateTime.truncate(starts_at, :second),
      scheduled_end: DateTime.truncate(ends_at, :second),
      duration_minutes: enr.offering.duration_minutes,
      status: :scheduled,
      price_cents: enr.offering.price_cents,
      currency: enr.offering.currency,
      teacher_id: enr.teacher_id,
      student_id: enr.student_id,
      instrument_id: enr.instrument_id,
      offering_id: enr.offering_id,
      enrollment_id: enr.id,
      booking_token: gen_token()
    })
  end

  defp add_series_event(enr, lesson, ends_at) do
    GoogleCalendar.insert_event(target_calendar(), %{
      summary: "Lesson — #{enr.contact_email} (weekly series)",
      description: "Series alternate.",
      location: studio_identity().address,
      starts_at: lesson.scheduled_start,
      ends_at: ends_at,
      timezone: cfg(:studio_timezone)
    })
  end

  @doc """
  Studio identity (name, email, address) for emails + calendar invites, sourced from config —
  NOT the teacher DB row — so a placeholder teacher email can't leak into an invite (#11).
  """
  @spec studio_identity() :: %{name: String.t(), email: String.t(), address: String.t()}
  def studio_identity do
    %{name: cfg(:organizer_name), email: cfg(:organizer_email), address: cfg(:studio_address)}
  end

  @doc """
  Structured studio address (`:street`, `:locality`, `:region`, `:country`) for the homepage
  and JSON-LD, sourced from the same config as `studio_identity/0`.
  """
  @spec studio_address_parts() :: keyword()
  def studio_address_parts, do: cfg(:studio_address_parts)

  # --- internals ---

  defp after_booking(lesson, teacher, instrument, params, ends_at) do
    lesson =
      case side_effect(fn -> write_event(lesson, instrument, params, ends_at) end) do
        {:ok, event_id} ->
          {:ok, updated} =
            lesson |> Lesson.changeset(%{google_event_id: event_id}) |> Repo.update()

          updated

        _ ->
          lesson
      end

    side_effect(fn ->
      Notifier.deliver_booking_emails(email_details(lesson, teacher, instrument, params, ends_at))
    end)

    side_effect(fn ->
      Analytics.record_event(%{
        verb: "lesson_booked",
        subject_type: "lesson",
        subject_id: lesson.id,
        metadata: %{
          "instrument" => params.instrument_slug,
          "duration_minutes" => params.duration_minutes,
          "online" => true
        }
      })
    end)

    lesson
  end

  defp write_event(lesson, instrument, params, ends_at, opts \\ []) do
    series_suffix = if Keyword.get(opts, :series?, false), do: " (weekly series)", else: ""

    GoogleCalendar.insert_event(target_calendar(), %{
      summary: "#{String.capitalize(instrument.name)} lesson — #{params.name}#{series_suffix}",
      description: "Online booking. #{params.email} #{params.phone}",
      location: studio_identity().address,
      starts_at: lesson.scheduled_start,
      ends_at: ends_at,
      timezone: cfg(:studio_timezone)
    })
  end

  # Write a series lesson's calendar event and persist the returned id on the lesson, so
  # cancel/skip/reschedule can later clean the event up (GH #5). Best-effort: runs inside
  # side_effect/1, and a write failure just leaves google_event_id nil.
  defp write_and_persist_event(lesson, instrument, params) do
    ends_at = DateTime.add(lesson.scheduled_start, lesson.duration_minutes, :minute)

    case write_event(lesson, instrument, params, ends_at, series?: true) do
      {:ok, event_id} ->
        {:ok, _updated} =
          lesson |> Lesson.changeset(%{google_event_id: event_id}) |> Repo.update()

      _ ->
        :ok
    end
  end

  defp email_details(lesson, _teacher, instrument, params, ends_at) do
    %{
      visitor_name: params.name,
      visitor_email: params.email,
      instrument: String.downcase(instrument.name),
      starts_at: lesson.scheduled_start,
      ends_at: ends_at,
      duration_minutes: params.duration_minutes,
      manage_url: MusicStudioWeb.Endpoint.url() <> "/book/manage/" <> lesson.booking_token,
      uid: lesson.id,
      organizer_email: studio_identity().email,
      organizer_name: studio_identity().name,
      studio_address: studio_identity().address,
      timezone: cfg(:studio_timezone)
    }
  end

  # Server-side required-contact check. The booking form marks name/email `required`, but
  # that is client-side only — a crafted request without them must fail cleanly, not crash
  # the transaction (upsert_student would call String.split(nil, ...) and raise).
  defp validate_contact(params) do
    cond do
      blank?(Map.get(params, :name)) -> {:error, :name_required}
      blank?(Map.get(params, :email)) -> {:error, :email_required}
      true -> :ok
    end
  end

  defp blank?(value), do: value |> to_string() |> String.trim() == ""

  defp upsert_student(params) do
    case Teaching.get_student_by_email(params.email) do
      nil ->
        [first | rest] = String.split(params.name, " ", parts: 2)

        Teaching.create_student(%{
          first_name: first,
          last_name: List.first(rest),
          email: params.email,
          phone: params.phone,
          status: "prospective"
        })

      student ->
        {:ok, student}
    end
  end

  defp booked_intervals(time_min, time_max) do
    Repo.all(
      from l in Lesson,
        where:
          l.status == :scheduled and is_nil(l.deleted_at) and
            l.scheduled_start < ^time_max and l.scheduled_end > ^time_min,
        select: %{starts_at: l.scheduled_start, ends_at: l.scheduled_end}
    )
  end

  # Recurring slots of active/paused series, projected into the window. These stay reserved
  # even on skipped/paused weeks (no scheduled Lesson row), so the student keeps their time.
  defp held_intervals(time_min, time_max) do
    Enrollment
    |> where([e], e.status in [:active, :paused] and is_nil(e.deleted_at))
    |> where([e], not is_nil(e.recurrence_weekday) and not is_nil(e.recurrence_time))
    |> preload(:offering)
    |> Repo.all()
    |> Enum.flat_map(&series_intervals(&1, time_min, time_max))
  end

  defp series_intervals(enrollment, time_min, time_max) do
    duration = enrollment.offering && enrollment.offering.duration_minutes

    if is_nil(duration) do
      []
    else
      # Hold the slot only through the series' real end (#16). Fall back to the school-year
      # term end for legacy rows written before ended_on was populated.
      horizon = enrollment.ended_on || Recurrence.term_end(enrollment.started_on)

      enrollment.started_on
      |> Recurrence.occurrence_dates(enrollment.recurrence_interval_weeks, horizon)
      |> Enum.map(fn date ->
        starts =
          Recurrence.occurrence_utc(
            date,
            enrollment.recurrence_time,
            enrollment.recurrence_timezone
          )

        %{starts_at: starts, ends_at: DateTime.add(starts, duration, :minute)}
      end)
      |> Enum.filter(fn %{starts_at: s, ends_at: e} ->
        DateTime.compare(s, time_max) == :lt and DateTime.compare(e, time_min) == :gt
      end)
    end
  end

  defp fetch_teacher do
    case Enum.find(Catalog.list_teachers(), & &1.active) do
      nil -> {:error, :no_teacher}
      teacher -> {:ok, teacher}
    end
  end

  defp fetch_instrument(slug) do
    case Enum.find(Catalog.list_instruments(), &(&1.slug == slug)) do
      nil -> {:error, :unknown_instrument}
      instrument -> {:ok, instrument}
    end
  end

  defp fetch_offering(duration) do
    case Enum.find(Catalog.list_offerings(), &(&1.duration_minutes == duration and &1.active)) do
      nil -> {:error, :unknown_offering}
      offering -> {:ok, offering}
    end
  end

  defp booking_error(errors) do
    if Keyword.has_key?(errors, :scheduled_start) do
      {:error, :slot_taken}
    else
      {:error, %Ecto.Changeset{errors: errors, valid?: false}}
    end
  end

  defp side_effect(fun) do
    fun.()
  rescue
    e ->
      Logger.error("booking side effect failed: #{Exception.message(e)}")
      {:error, e}
  end

  defp target_calendar, do: Credentials.target_calendar_id()

  defp lesson_email_details(lesson) do
    %{
      visitor_name: full_name(lesson.student),
      visitor_email: lesson.student.email,
      instrument: (lesson.instrument && String.downcase(lesson.instrument.name)) || "music",
      starts_at: lesson.scheduled_start,
      ends_at: lesson.scheduled_end,
      duration_minutes: lesson.duration_minutes,
      manage_url: MusicStudioWeb.Endpoint.url() <> "/book/manage/" <> lesson.booking_token,
      uid: lesson.id,
      organizer_email: studio_identity().email,
      organizer_name: studio_identity().name,
      studio_address: studio_identity().address,
      timezone: cfg(:studio_timezone)
    }
  end

  defp full_name(%{first_name: f, last_name: nil}), do: f
  defp full_name(%{first_name: f, last_name: l}), do: String.trim("#{f} #{l}")

  defp gen_token, do: 24 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  defp cfg(key),
    do: Keyword.fetch!(Application.get_env(:music_studio, MusicStudio.Scheduling), key)
end
