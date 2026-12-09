defmodule MusicStudio.Billing.CheckoutLiveKeyTest do
  # Mutates the global :stripe app env, so it must not run alongside other tests.
  use MusicStudio.DataCase, async: false

  alias MusicStudio.Billing
  alias MusicStudio.Billing.Checkout
  alias MusicStudio.Billing.Payment

  setup do
    original = Application.fetch_env!(:music_studio, :stripe)
    on_exit(fn -> Application.put_env(:music_studio, :stripe, original) end)
    %{original: original}
  end

  for key <- ["sk_live_x", "rk_live_x"] do
    test "a #{key} key accepts a livemode session", %{original: original} do
      Application.put_env(
        :music_studio,
        :stripe,
        Keyword.put(original, :secret_key, unquote(key))
      )

      {:ok, invoice} =
        Billing.create_invoice(%{
          status: :open,
          currency: "CAD",
          subtotal_cents: 6000,
          total_cents: 6000
        })

      session = %{
        "id" => "cs_live_#{System.unique_integer([:positive])}",
        "client_reference_id" => invoice.id,
        "amount_total" => 6000,
        "currency" => "cad",
        "payment_status" => "paid",
        "livemode" => true,
        "payment_intent" => "pi_live_1",
        "total_details" => %{"amount_tax" => 0}
      }

      assert {:ok, %Payment{}} = Checkout.fulfill_session(session)
    end
  end
end
