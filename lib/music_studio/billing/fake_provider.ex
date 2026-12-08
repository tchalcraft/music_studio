if Application.compile_env(:music_studio, :fake_payments, false) do
  defmodule MusicStudio.Billing.FakeProvider do
    @moduledoc """
    Stripe stand-in for dev/test (never compiled in prod). Checkout opens a local page whose
    "Simulate success" feeds a Stripe-shaped session into the real `Checkout.fulfill_session/1`,
    so swapping in live Stripe later changes only configuration.
    """
    @behaviour MusicStudio.Billing.PaymentProvider

    use MusicStudioWeb, :verified_routes

    alias MusicStudio.Billing.Invoice

    @salt "fake checkout"
    @max_age 3600

    @impl true
    def create_checkout_session(%Invoice{} = invoice, opts) do
      id = "cs_fake_" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

      claims = %{
        "id" => id,
        "invoice_id" => invoice.id,
        "amount" => invoice.total_cents,
        "currency" => String.downcase(invoice.currency || "cad"),
        "success_url" => Keyword.fetch!(opts, :success_url),
        "cancel_url" => Keyword.fetch!(opts, :cancel_url)
      }

      token = Phoenix.Token.sign(MusicStudioWeb.Endpoint, @salt, claims)
      {:ok, %{id: id, url: url(~p"/fake-checkout/#{token}")}}
    end

    @doc "Decodes a checkout token into a paid, Stripe-shaped Checkout Session map."
    def session_for(token) do
      case Phoenix.Token.verify(MusicStudioWeb.Endpoint, @salt, token, max_age: @max_age) do
        {:ok, c} ->
          {:ok,
           %{
             "id" => c["id"],
             "client_reference_id" => c["invoice_id"],
             "metadata" => %{"invoice_id" => c["invoice_id"]},
             "amount_total" => c["amount"],
             "currency" => c["currency"],
             "payment_status" => "paid",
             "livemode" => false,
             "payment_intent" => "pi_fake_" <> String.replace_prefix(c["id"], "cs_fake_", ""),
             "total_details" => %{"amount_tax" => 0},
             "success_url" => c["success_url"],
             "cancel_url" => c["cancel_url"]
           }}

        {:error, _} ->
          {:error, :invalid_token}
      end
    end
  end
end
