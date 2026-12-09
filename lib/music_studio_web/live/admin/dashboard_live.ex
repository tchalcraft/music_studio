defmodule MusicStudioWeb.Admin.DashboardLive do
  @moduledoc "Studio admin home. Billing, attendance and payments pages hang off /admin."
  use MusicStudioWeb, :live_view

  @impl true
  def mount(_params, _session, socket), do: {:ok, assign(socket, :page_title, "Studio admin")}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <section id="admin-dashboard" class="ms-section">
        <h1 class="ms-card__title">Studio admin</h1>
        <p class="ms-note">Signed in as <span id="admin-actor">{@current_actor}</span></p>
      </section>
    </Layouts.app>
    """
  end
end
