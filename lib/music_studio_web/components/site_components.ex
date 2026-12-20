defmodule MusicStudioWeb.SiteComponents do
  @moduledoc """
  Header and footer shared by the public marketing pages (`HomeLive`,
  `PianoLessonsLive`). Anchor links point at `/` so they work from any page.
  """
  use MusicStudioWeb, :html

  @doc """
  Top navigation. Pass `prefix=""` on the home page so section links scroll in place;
  other pages keep the default `"/"` and navigate back to the home sections.
  """
  attr :prefix, :string, default: "/"

  def site_header(assigns) do
    ~H"""
    <header class="ms-nav">
      <div class="ms-container ms-nav__inner">
        <a href={@prefix <> "#top"} class="ms-nav__brand">Tristan Chalcraft Music</a>
        <nav class="ms-nav__links">
          <a class="ms-nav__link" href={@prefix <> "#about"}>About</a>
          <a class="ms-nav__link" href={@prefix <> "#lessons"}>Lessons &amp; Rates</a>
          <a class="ms-nav__link" href={@prefix <> "#booking"}>Booking</a>
          <a class="ms-nav__link" href={@prefix <> "#contact"}>Contact</a>
        </nav>
        <.link navigate={~p"/book"} class="ms-btn ms-btn--primary">Book a session</.link>
      </div>
    </header>
    """
  end

  def site_footer(assigns) do
    identity = MusicStudio.Scheduling.studio_identity()
    assigns = assign(assigns, address: identity.address, email: identity.email)

    ~H"""
    <footer class="ms-footer">
      <div class="ms-container" style="padding-block:2rem">
        <p>
          © {Date.utc_today().year} Tristan Chalcraft Music · Music lessons in White Rock, BC
        </p>
        <p style="margin-top:0.5rem">{@address}</p>
        <p style="margin-top:0.5rem">
          Email <a id="footer-email" href={"mailto:" <> @email}>{@email}</a>
        </p>
      </div>
    </footer>
    """
  end
end
