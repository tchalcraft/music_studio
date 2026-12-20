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
    ~H"""
    <footer class="ms-footer">
      <div class="ms-container" style="padding-block:2rem">
        <p>
          © {Date.utc_today().year} Tristan Chalcraft Music · Music lessons in the Greater
          Vancouver area.
        </p>
        <p style="margin-top:0.5rem">
          Email <a href="mailto:tchalcraftmusic@gmail.com">tchalcraftmusic@gmail.com</a>
        </p>
      </div>
    </footer>
    """
  end
end
