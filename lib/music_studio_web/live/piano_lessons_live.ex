defmodule MusicStudioWeb.PianoLessonsLive do
  @moduledoc """
  Landing page for piano lessons in White Rock (the target of piano search ads).
  Rates come from the catalog so they follow any rate-card change automatically.
  """
  use MusicStudioWeb, :live_view

  import MusicStudioWeb.SiteComponents

  alias MusicStudio.Catalog
  alias MusicStudioWeb.Tracking

  @meta_description "Piano lessons in White Rock, BC for beginners, returning players, and kids, from a Capilano University piano diploma holder. In person at a local studio."

  @impl true
  def mount(_params, _session, socket) do
    offerings =
      Catalog.list_offerings()
      |> Enum.filter(& &1.active)
      |> Enum.sort_by(& &1.duration_minutes, :desc)

    {:ok,
     socket
     |> Tracking.enable()
     |> assign(:page_title, "Piano Lessons in White Rock")
     |> assign(:meta_description, @meta_description)
     |> assign(:offerings, offerings)
     |> assign(:lowest, Enum.min_by(offerings, & &1.price_cents, fn -> nil end))}
  end

  defp dollars(cents) when rem(cents, 100) == 0, do: "$#{div(cents, 100)}"
  defp dollars(cents), do: "$#{:erlang.float_to_binary(cents / 100, decimals: 2)}"

  @impl true
  def render(assigns) do
    ~H"""
    <div class="ms-root">
      <Layouts.flash_group flash={@flash} />
      <.site_header />

      <main id="top">
        <section class="ms-section">
          <div class="ms-container">
            <p class="ms-eyebrow">Piano · White Rock, BC</p>
            <h1 class="ms-h1" style="margin-top:1rem;max-width:18ch">
              Piano lessons in White Rock
            </h1>
            <p class="ms-lead" style="margin-top:1.5rem;max-width:44ch">
              In-person piano lessons at a local studio, for beginners, returning players,
              and young students.
              <span :if={@lowest}>
                Lessons from {dollars(@lowest.price_cents)} ({@lowest.duration_minutes} min).
              </span>
            </p>
            <div style="margin-top:2rem;display:flex;gap:0.75rem;flex-wrap:wrap;align-items:center">
              <.link navigate={~p"/book?instrument=piano"} class="ms-btn ms-btn--primary">
                Book a piano lesson
              </.link>
            </div>
          </div>
        </section>

        <section id="who" class="ms-section ms-section--tint">
          <div class="ms-container">
            <h2 class="ms-h2">Who piano lessons are for</h2>
            <div class="ms-grid ms-grid--3" style="margin-top:2rem">
              <div class="ms-card">
                <div class="ms-card__title">Beginners</div>
                <p class="ms-prose" style="margin-top:0.5rem">
                  Never touched a keyboard? Start at the beginning, at a pace that suits you.
                </p>
              </div>
              <div class="ms-card">
                <div class="ms-card__title">Returning players</div>
                <p class="ms-prose" style="margin-top:0.5rem">
                  Picking piano back up after a break? Rebuild your skills and get playing again.
                </p>
              </div>
              <div class="ms-card">
                <div class="ms-card__title">Parents of young students</div>
                <p class="ms-prose" style="margin-top:0.5rem">
                  Looking for lessons for your child? All ages and levels are welcome.
                </p>
              </div>
            </div>
          </div>
        </section>

        <section id="teacher" class="ms-section">
          <div class="ms-container">
            <h2 class="ms-h2">Your piano teacher</h2>
            <div class="ms-prose" style="margin-top:1rem;max-width:60ch">
              <p>
                Tristan Chalcraft began his post-secondary music studies at Capilano University,
                earning a diploma in Piano (alongside diplomas in Voice and Conducting). He is
                an accomplished pianist and organist, and years of experience as both performer
                and educator let him bring a versatile, well-rounded approach to every lesson.
              </p>
            </div>
          </div>
        </section>

        <section id="learn" class="ms-section ms-section--tint">
          <div class="ms-container">
            <h2 class="ms-h2">What you'll learn</h2>
            <ul class="ms-list" style="margin-top:1rem">
              <li>Reading music</li>
              <li>Technique at the keyboard</li>
              <li>Theory and musicianship</li>
              <li>Repertoire chosen to fit your goals, at your pace</li>
            </ul>
          </div>
        </section>

        <section id="rates" class="ms-section">
          <div class="ms-container">
            <h2 class="ms-h2">Rates</h2>
            <div :if={@lowest} class="ms-card" style="margin-top:1.5rem;max-width:32rem">
              <p class="ms-lead">
                Lessons from {dollars(@lowest.price_cents)} ({@lowest.duration_minutes} min)
              </p>
              <table class="ms-rates" style="margin-top:0.75rem">
                <thead>
                  <tr>
                    <th>Lesson length</th><th>Rate</th>
                  </tr>
                </thead>
                <tbody>
                  <tr :for={o <- @offerings}>
                    <td>{o.duration_minutes} minutes</td><td>{dollars(o.price_cents)}</td>
                  </tr>
                </tbody>
              </table>
              <p class="ms-note" style="margin-top:0.75rem">Payment by cash or e-transfer.</p>
            </div>
          </div>
        </section>

        <section id="book" class="ms-section ms-section--tint">
          <div class="ms-container" style="max-width:38rem">
            <h2 class="ms-h2">Ready to start?</h2>
            <p class="ms-lead" style="margin-top:0.75rem">
              Choose your lesson length, pick a time that works, and you're set.
            </p>
            <div style="margin-top:1.5rem;display:flex;gap:1rem;flex-wrap:wrap;align-items:center">
              <.link navigate={~p"/book?instrument=piano"} class="ms-btn ms-btn--primary">
                Book a piano lesson
              </.link>
              <a href={~p"/#contact"} class="ms-btn ms-btn--ghost">Have a question? Ask Tristan</a>
            </div>
          </div>
        </section>
      </main>

      <.site_footer />
    </div>
    """
  end
end
