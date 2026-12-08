if Application.compile_env(:music_studio, :fake_payments, false) do
  defmodule MusicStudioWeb.FakeCheckoutLive do
    @moduledoc "Dev/test-only stand-in for Stripe's hosted Checkout page."
    use MusicStudioWeb, :live_view

    alias MusicStudio.Billing.{Checkout, FakeProvider}

    @impl true
    def mount(%{"token" => token}, _session, socket) do
      {:ok, assign(socket, session: FakeProvider.session_for(token), page_title: "Fake checkout")}
    end

    @impl true
    def handle_event("success", _params, %{assigns: %{session: {:ok, s}}} = socket) do
      {:ok, _} = Checkout.fulfill_session(s)
      {:noreply, go(socket, s["success_url"])}
    end

    def handle_event("cancel", _params, %{assigns: %{session: {:ok, s}}} = socket),
      do: {:noreply, go(socket, s["cancel_url"])}

    # Real return URLs are absolute (`url(~p"…")`); tests use local paths.
    defp go(socket, "/" <> _ = path), do: redirect(socket, to: path)
    defp go(socket, url), do: redirect(socket, external: url)

    @impl true
    def render(assigns) do
      ~H"""
      <div class="ms-root">
        <main class="ms-section">
          <div class="ms-container" style="max-width:32rem">
            <%= case @session do %>
              <% {:ok, s} -> %>
                <div class="ms-card" id="fake-checkout">
                  <h1 class="ms-card__title">Test checkout (no real money)</h1>
                  <p class="ms-note">
                    Amount: {s["amount_total"]} cents {String.upcase(s["currency"])}
                  </p>
                  <button id="fake-pay-success" class="ms-btn" phx-click="success">Simulate success</button>
                  <button id="fake-pay-cancel" class="ms-btn" phx-click="cancel">Cancel</button>
                </div>
              <% _ -> %>
                <div class="ms-card" id="fake-checkout-invalid">
                  <h1 class="ms-card__title">Checkout link expired</h1>
                </div>
            <% end %>
          </div>
        </main>
      </div>
      """
    end
  end
end
