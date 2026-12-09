defmodule MusicStudioWeb.FakeCheckoutLiveTest do
  use MusicStudioWeb.ConnCase

  import Phoenix.LiveViewTest

  alias MusicStudio.Billing
  alias MusicStudio.Billing.{FakeProvider, Payment}
  alias MusicStudio.Repo

  test "simulating success records a :stripe payment once and marks the invoice paid", %{
    conn: conn
  } do
    {:ok, invoice} =
      Billing.create_invoice(%{
        status: :open,
        currency: "CAD",
        subtotal_cents: 5000,
        total_cents: 5000
      })

    {:ok, %{url: url}} =
      FakeProvider.create_checkout_session(invoice, success_url: "/ok", cancel_url: "/no")

    path = URI.parse(url).path

    {:ok, view, _} = live(conn, path)

    assert {:error, {:redirect, %{to: "/ok"}}} =
             view |> element("#fake-pay-success") |> render_click()

    {:ok, view, _} = live(conn, path)
    view |> element("#fake-pay-success") |> render_click()

    assert [%Payment{method: :stripe, amount_cents: 5000}] = Repo.all(Payment)
    assert Billing.get_invoice(invoice.id).status == :paid
  end
end
