defmodule MusicStudioWeb.HomeLive do
  @moduledoc """
  The public marketing site: a single scrolling page (Hero → About →
  Lessons & Rates → Contact) with an inquiry form wired to `MusicStudio.Leads`.

  Interim implementation while the CMS decision (Beacon vs. alternatives) is pending
  — see the project `checkpoint.md`. The section markup and the `ms-` design-system
  classes port directly into a Beacon page template + site stylesheet later.
  """
  use MusicStudioWeb, :live_view

  alias MusicStudio.Leads
  alias MusicStudio.Leads.Lead
  alias MusicStudio.Leads.Notifier
  alias MusicStudioWeb.FormGuard
  alias MusicStudioWeb.Prices
  alias MusicStudioWeb.Tracking

  import MusicStudioWeb.FormGuard, only: [turnstile: 1]
  import MusicStudioWeb.SiteComponents

  on_mount FormGuard

  @instrument_options [{"Voice", "voice"}, {"Piano", "piano"}, {"Guitar", "guitar"}]

  @impl true
  def mount(_params, _session, socket) do
    address = MusicStudio.Scheduling.studio_identity().address
    query = URI.encode_www_form(address)

    {:ok,
     socket
     |> Tracking.enable()
     |> assign(:canonical_url, MusicStudioWeb.SEO.canonical_url("/"))
     |> assign(:address, address)
     |> assign(:offerings, MusicStudio.Catalog.list_offerings())
     |> assign(:maps_url, "https://www.google.com/maps/search/?api=1&query=" <> query)
     |> assign(:map_embed_url, "https://maps.google.com/maps?q=" <> query <> "&output=embed")
     |> assign(:page_title, "Voice, Piano & Guitar Lessons")
     |> assign(:sent, false)
     |> assign_form(Leads.change_lead(%Lead{}))}
  end

  @impl true
  def handle_event("validate", %{"lead" => params}, socket) do
    changeset =
      %Lead{}
      |> Leads.change_lead(params)
      |> Map.put(:action, :validate)

    {:noreply, socket |> assign(:sent, false) |> assign_form(changeset)}
  end

  def handle_event("submit", %{"lead" => lead_params} = params, socket) do
    case FormGuard.check(socket, :inquiry, params) do
      :ok -> create_lead(socket, lead_params)
      {:error, message, socket} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  defp create_lead(socket, params) do
    case Leads.create_lead(params) do
      {:ok, lead} ->
        # Best-effort notification. The lead is already saved, so always confirm to the
        # visitor even if the email fails — Notifier never raises and logs its own errors.
        _ = Notifier.deliver_inquiry_notification(lead)

        {:noreply,
         socket
         |> assign(:sent, true)
         |> Tracking.track(:enquiry_submitted, %{instrument: lead.instrument})
         |> assign_form(Leads.change_lead(%Lead{}))
         |> FormGuard.reset_widget()}

      {:error, changeset} ->
        {:noreply, assign_form(socket, changeset)}
    end
  end

  defp assign_form(socket, changeset) do
    assign(socket, :form, to_form(changeset, as: :lead))
  end

  # Interpolate changeset error placeholders (e.g. %{count}) without Gettext domains.
  defp error_message({msg, opts}) do
    Enum.reduce(opts, msg, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", to_string(value))
    end)
  end

  defp field_errors(field) do
    if Phoenix.Component.used_input?(field), do: field.errors, else: []
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :instrument_options, @instrument_options)

    ~H"""
    <div class="ms-root">
      <%!-- This page doesn't use Layouts.app, so render flash messages here. --%>
      <Layouts.flash_group flash={@flash} />
      <.site_header prefix="" />

      <main id="top">
        <%!-- Hero --%>
        <section class="ms-section">
          <div class="ms-container">
            <p class="ms-eyebrow">Voice · Piano · Guitar</p>
            <h1 class="ms-h1" style="margin-top:1rem;max-width:18ch">
              Music lessons for every age and stage.
            </h1>
            <p class="ms-lead" style="margin-top:1.5rem;max-width:42ch">
              Voice, piano, and guitar lessons from a professional opera singer — in a
              welcoming local studio, for beginners and returning musicians alike.
            </p>
            <div style="margin-top:2rem;display:flex;gap:0.75rem;flex-wrap:wrap">
              <a class="ms-btn ms-btn--primary" href="#contact">Inquire about lessons</a>
              <a class="ms-btn ms-btn--ghost" href="#lessons">See lessons &amp; rates</a>
            </div>
          </div>
        </section>

        <%!-- About --%>
        <section id="about" class="ms-section ms-section--tint">
          <div class="ms-container">
            <p class="ms-eyebrow">About</p>
            <h2 class="ms-h2" style="margin-top:0.75rem">Meet your teacher</h2>
            <img
              src={~p"/images/tristan.jpeg"}
              alt="Tristan Chalcraft"
              class="ms-avatar"
              width="176"
              height="176"
            />
            <div
              class="ms-grid"
              style="margin-top:2rem;grid-template-columns:1fr;gap:2.5rem"
            >
              <div class="ms-prose" style="max-width:60ch">
                <p>
                  Tristan began his post-secondary music studies at Capilano University,
                  earning diplomas in Piano, Voice, and Conducting, then completed a
                  Bachelor of Music in Voice at the University of Victoria, where he was
                  awarded the Bea Scott Scholarship in 2014. In 2010 he received the City
                  of White Rock Award for Musical Excellence.
                </p>
                <p>
                  A professional opera singer, Tristan has performed with acclaimed
                  ensembles including the Vancouver Opera Chorus, Vancouver Chamber Choir,
                  Laudate Singers, and Vox Humana, and has appeared as a soloist with the
                  University of Victoria Orchestra, Vancouver Chamber Choir, and Vancouver
                  Bach Choir. He is also an accomplished pianist, organist, and guitarist.
                </p>
                <p>
                  Years of experience as both performer and educator let him bring a
                  versatile, well-rounded approach to every lesson.
                </p>
              </div>
              <div>
                <h3 class="ms-h3" style="margin-bottom:1rem">Training &amp; honours</h3>
                <ul class="ms-list">
                  <li>Diplomas in Piano, Voice &amp; Conducting — Capilano University</li>
                  <li>Bachelor of Music, Voice — University of Victoria</li>
                  <li>Bea Scott Scholarship, 2014</li>
                  <li>City of White Rock Award for Musical Excellence, 2010</li>
                </ul>
              </div>
            </div>
          </div>
        </section>

        <%!-- Lessons & Rates --%>
        <section id="lessons" class="ms-section">
          <div class="ms-container">
            <p class="ms-eyebrow">Lessons</p>
            <h2 class="ms-h2" style="margin-top:0.75rem">What I teach</h2>
            <p class="ms-lead" style="margin-top:0.75rem;max-width:44ch">
              All ages and levels welcome, in person at a local studio.
            </p>

            <div class="ms-grid ms-grid--3" style="margin-top:2rem">
              <div class="ms-card">
                <div class="ms-card__title" style="display:flex;align-items:center;gap:0.5rem">
                  <span style="color:var(--ms-accent-text);display:inline-flex">
                    <.icon name="hero-musical-note" class="size-5" />
                  </span>
                  Voice
                </div>
                <p class="ms-prose" style="margin-top:0.5rem">
                  Technique, breath, and repertoire across classical and contemporary
                  styles — from first lessons to audition prep.
                </p>
              </div>
              <div id="piano" class="ms-card">
                <div class="ms-card__title" style="display:flex;align-items:center;gap:0.5rem">
                  <span style="color:var(--ms-accent-text);display:inline-flex">
                    <.icon name="hero-musical-note" class="size-5" />
                  </span>
                  Piano
                </div>
                <p class="ms-prose" style="margin-top:0.5rem">
                  Beginners to returning players, kids and adults: reading music, technique,
                  and musicianship at the keyboard, tailored to each student's goals and pace.
                </p>
                <div style="margin-top:1rem;display:flex;gap:0.75rem;flex-wrap:wrap">
                  <.link navigate={~p"/book?instrument=piano"} class="ms-btn ms-btn--primary">
                    Book a piano lesson
                  </.link>
                  <.link navigate={~p"/piano-lessons"} class="ms-btn ms-btn--ghost">
                    More about piano lessons
                  </.link>
                </div>
              </div>
              <div class="ms-card">
                <div class="ms-card__title" style="display:flex;align-items:center;gap:0.5rem">
                  <span style="color:var(--ms-accent-text);display:inline-flex">
                    <.icon name="hero-musical-note" class="size-5" />
                  </span>
                  Guitar
                </div>
                <p class="ms-prose" style="margin-top:0.5rem">
                  Chords, technique, and songs on acoustic or electric guitar — for
                  beginner to intermediate players just starting out or picking it back up.
                </p>
              </div>
            </div>

            <div class="ms-card" style="margin-top:2rem;max-width:32rem">
              <h3 class="ms-h3" style="margin-bottom:0.75rem">Rates</h3>
              <table class="ms-rates">
                <thead>
                  <tr>
                    <th>Lesson length</th><th>Rate</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={o <- @offerings}>
                    <td>{o.duration_minutes} minutes</td><td>{Prices.dollars(o.price_cents)}</td>
                  </tr>
                </tbody>
              </table>
              <p class="ms-note" style="margin-top:0.75rem">Payment by cash or e-transfer.</p>
              <p class="ms-note" style="margin-top:0.35rem">
                <strong>Scheduling policy:</strong>
                cancel or reschedule with at least 24 hours' notice. Recurring lessons can be
                paused for up to one month, and your regular time stays reserved while paused.
              </p>
            </div>
          </div>
        </section>

        <%!-- Booking --%>
        <section id="booking" class="ms-section">
          <div class="ms-container" style="max-width:38rem">
            <p class="ms-eyebrow">Booking</p>
            <h2 class="ms-h2" style="margin-top:0.75rem">Book a lesson online</h2>
            <p class="ms-lead" style="margin-top:0.75rem">
              Choose your instrument and lesson length, pick a time that works, and you're
              set — book a single lesson, or reserve a weekly (or every-other-week) spot for
              the school year. You'll get an email confirmation with a calendar invite.
            </p>
            <div style="margin-top:1.5rem">
              <.link navigate={~p"/book"} class="ms-btn ms-btn--primary">Book a session</.link>
            </div>
          </div>
        </section>

        <%!-- Where to find us --%>
        <section id="location" class="ms-section">
          <div class="ms-container" style="max-width:38rem">
            <p class="ms-eyebrow">Location</p>
            <h2 class="ms-h2" style="margin-top:0.75rem">Where to find us</h2>
            <address class="ms-prose" style="margin-top:0.75rem;font-style:normal">
              {@address}
            </address>
            <p style="margin-top:0.75rem">
              <a
                href={@maps_url}
                target="_blank"
                rel="noopener"
                class="ms-btn ms-btn--ghost"
              >
                Open in Google Maps
              </a>
            </p>
            <iframe
              src={@map_embed_url}
              title="Map showing the studio location"
              loading="lazy"
              referrerpolicy="strict-origin-when-cross-origin"
              style="margin-top:1rem;width:100%;aspect-ratio:4/3;border:0;border-radius:0.75rem"
            ></iframe>
          </div>
        </section>

        <%!-- Contact --%>
        <section id="contact" class="ms-section ms-section--tint">
          <div class="ms-container" style="max-width:38rem">
            <p class="ms-eyebrow">Contact</p>
            <h2 class="ms-h2" style="margin-top:0.75rem">Inquire about lessons</h2>
            <p class="ms-lead" style="margin-top:0.75rem">
              Tell me a little about who the lessons are for and what you'd like to learn.
            </p>

            <div
              :if={@sent}
              class="ms-card"
              style="margin-top:1.5rem;border-color:var(--ms-accent)"
              role="status"
            >
              <strong>Thank you — your inquiry has been sent.</strong>
              <p class="ms-prose" style="margin-top:0.35rem">
                I'll be in touch by email as soon as I can.
              </p>
            </div>

            <.form
              for={@form}
              phx-change="validate"
              phx-submit="submit"
              style="margin-top:1.5rem"
            >
              <div class="ms-field">
                <label class="ms-label" for={@form[:name].id}>Name</label>
                <input
                  class="ms-input"
                  type="text"
                  id={@form[:name].id}
                  name={@form[:name].name}
                  value={Phoenix.HTML.Form.normalize_value("text", @form[:name].value)}
                  autocomplete="name"
                  required
                />
                <span :for={err <- field_errors(@form[:name])} class="ms-error">
                  {error_message(err)}
                </span>
              </div>

              <div class="ms-field">
                <label class="ms-label" for={@form[:email].id}>Email</label>
                <input
                  class="ms-input"
                  type="email"
                  id={@form[:email].id}
                  name={@form[:email].name}
                  value={Phoenix.HTML.Form.normalize_value("email", @form[:email].value)}
                  autocomplete="email"
                  required
                />
                <span :for={err <- field_errors(@form[:email])} class="ms-error">
                  {error_message(err)}
                </span>
              </div>

              <div class="ms-field">
                <label class="ms-label" for={@form[:instrument].id}>Instrument</label>
                <select
                  class="ms-select"
                  id={@form[:instrument].id}
                  name={@form[:instrument].name}
                >
                  <option value="">Choose one…</option>
                  <option
                    :for={{label, value} <- @instrument_options}
                    value={value}
                    selected={to_string(@form[:instrument].value) == value}
                  >
                    {label}
                  </option>
                </select>
                <span :for={err <- field_errors(@form[:instrument])} class="ms-error">
                  {error_message(err)}
                </span>
              </div>

              <div class="ms-field">
                <label class="ms-label" for={@form[:message].id}>Message</label>
                <textarea
                  class="ms-textarea"
                  id={@form[:message].id}
                  name={@form[:message].name}
                  placeholder="Who are the lessons for? What would you like to learn?"
                >{Phoenix.HTML.Form.normalize_value("textarea", @form[:message].value)}</textarea>
                <span :for={err <- field_errors(@form[:message])} class="ms-error">
                  {error_message(err)}
                </span>
              </div>

              <.turnstile id="inquiry-turnstile" />

              <button type="submit" class="ms-btn ms-btn--primary ms-btn--block">
                Send inquiry
              </button>
            </.form>
          </div>
        </section>
      </main>

      <.site_footer />
    </div>
    """
  end
end
