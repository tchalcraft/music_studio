defmodule MusicStudio.Billing.FakeProviderTest do
  use MusicStudio.DataCase, async: true

  alias MusicStudio.Billing
  alias MusicStudio.Billing.FakeProvider

  setup do
    {:ok, invoice} =
      Billing.create_invoice(%{
        status: :open,
        currency: "CAD",
        subtotal_cents: 7000,
        total_cents: 7000
      })

    %{invoice: invoice}
  end

  test "opens a local fake checkout carrying a signed token", %{invoice: invoice} do
    assert {:ok, %{id: "cs_fake_" <> _, url: url}} =
             FakeProvider.create_checkout_session(invoice,
               success_url: "http://x/s",
               cancel_url: "http://x/c"
             )

    assert url =~ "/fake-checkout/"
  end

  test "the token round-trips to a Stripe-shaped paid session for that invoice", %{
    invoice: invoice
  } do
    {:ok, %{id: id, url: url}} =
      FakeProvider.create_checkout_session(invoice, success_url: "s", cancel_url: "c")

    token = url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()
    assert {:ok, session} = FakeProvider.session_for(token)

    assert %{
             "id" => ^id,
             "client_reference_id" => inv_id,
             "amount_total" => 7000,
             "currency" => "cad",
             "payment_status" => "paid",
             "livemode" => false
           } = session

    assert inv_id == invoice.id
  end

  test "a tampered token is rejected" do
    assert {:error, :invalid_token} = FakeProvider.session_for("not-a-token")
  end
end
