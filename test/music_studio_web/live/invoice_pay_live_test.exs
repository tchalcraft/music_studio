defmodule MusicStudioWeb.InvoicePayLiveTest do
  use MusicStudioWeb.ConnCase

  import Phoenix.LiveViewTest

  alias MusicStudio.Billing

  defp create_invoice(status) do
    {:ok, invoice} =
      Billing.create_invoice(%{
        status: status,
        currency: "CAD",
        subtotal_cents: 6000,
        total_cents: 6000,
        issued_on: Date.utc_today()
      })

    invoice
  end

  test "renders the invoice amount and a pay button for an open invoice", %{conn: conn} do
    invoice = create_invoice(:open)

    {:ok, view, _html} = live(conn, ~p"/invoices/#{invoice.id}/pay")

    assert has_element?(view, "#pay-now")
    assert has_element?(view, "#invoice-subtotal", "$60.00 CAD")
  end

  test "shows a paid state for a paid invoice", %{conn: conn} do
    invoice = create_invoice(:paid)

    {:ok, view, _html} = live(conn, ~p"/invoices/#{invoice.id}/pay")

    assert has_element?(view, "#invoice-paid")
    refute has_element?(view, "#pay-now")
  end

  test "shows a not-found state for an unknown invoice", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/invoices/#{Ecto.UUID.generate()}/pay")

    assert has_element?(view, "#invoice-not-found")
  end

  test "the success page thanks the payer", %{conn: conn} do
    invoice = create_invoice(:open)

    {:ok, view, _html} = live(conn, ~p"/invoices/#{invoice.id}/pay/success")

    assert has_element?(view, "#pay-success")
  end

  test "with card payments off, shows e-transfer instructions and no pay button", %{conn: conn} do
    Application.put_env(
      :music_studio,
      :payments,
      Keyword.put(Application.fetch_env!(:music_studio, :payments), :card_payments_enabled, false)
    )

    on_exit(fn ->
      Application.put_env(
        :music_studio,
        :payments,
        Keyword.put(
          Application.fetch_env!(:music_studio, :payments),
          :card_payments_enabled,
          true
        )
      )
    end)

    invoice = create_invoice(:open)
    {:ok, view, _} = live(conn, ~p"/invoices/#{invoice.id}/pay")
    refute has_element?(view, "#pay-now")
    assert has_element?(view, "#pay-by-etransfer")
  end

  test "a draft invoice can't be paid", %{conn: conn} do
    invoice = create_invoice(:draft)
    {:ok, view, _} = live(conn, ~p"/invoices/#{invoice.id}/pay")
    refute has_element?(view, "#pay-now")
  end

  describe "pay event guard" do
    defmodule SpyProvider do
      @behaviour MusicStudio.Billing.PaymentProvider
      def create_checkout_session(_invoice, _opts) do
        send(:persistent_term.get({__MODULE__, :pid}), :provider_called)
        {:ok, %{id: "cs_spy", url: "http://spy/checkout"}}
      end
    end

    setup do
      :persistent_term.put({SpyProvider, :pid}, self())
      original = Application.fetch_env!(:music_studio, :payments)
      Application.put_env(:music_studio, :payments, Keyword.put(original, :provider, SpyProvider))

      on_exit(fn ->
        Application.put_env(:music_studio, :payments, original)
        :persistent_term.erase({SpyProvider, :pid})
      end)
    end

    test "a draft invoice starts no checkout", %{conn: conn} do
      invoice = create_invoice(:draft)
      {:ok, view, _} = live(conn, ~p"/invoices/#{invoice.id}/pay")
      assert render_click(view, "pay", %{}) =~ "can&#39;t be paid by card"
      refute_received :provider_called
    end

    test "an open invoice with card payments off starts no checkout", %{conn: conn} do
      original = Application.fetch_env!(:music_studio, :payments)

      Application.put_env(
        :music_studio,
        :payments,
        Keyword.put(original, :card_payments_enabled, false)
      )

      invoice = create_invoice(:open)
      {:ok, view, _} = live(conn, ~p"/invoices/#{invoice.id}/pay")
      assert render_click(view, "pay", %{}) =~ "can&#39;t be paid by card"
      refute_received :provider_called
    end

    test "a zero-total invoice shows no pay options and starts no checkout", %{conn: conn} do
      {:ok, invoice} =
        Billing.create_invoice(%{
          status: :open,
          currency: "CAD",
          subtotal_cents: 5000,
          total_cents: 0
        })

      {:ok, view, _} = live(conn, ~p"/invoices/#{invoice.id}/pay")
      refute has_element?(view, "#pay-now")
      refute has_element?(view, "#pay-by-etransfer")
      assert render_click(view, "pay", %{}) =~ "can&#39;t be paid by card"
      refute_received :provider_called
    end

    test "an invoice voided after mount can't start a checkout", %{conn: conn} do
      invoice = create_invoice(:open)
      {:ok, view, _} = live(conn, ~p"/invoices/#{invoice.id}/pay")
      assert has_element?(view, "#pay-now")

      {:ok, _} = invoice |> Ecto.Changeset.change(status: :void) |> MusicStudio.Repo.update()

      assert render_click(view, "pay", %{}) =~ "can&#39;t be paid by card"
      refute_received :provider_called
    end

    test "a not-found invoice doesn't crash or start checkout", %{conn: conn} do
      {:ok, view, _} = live(conn, ~p"/invoices/#{Ecto.UUID.generate()}/pay")
      assert render_click(view, "pay", %{}) =~ "invoice-not-found"
      refute_received :provider_called
    end
  end

  test "shows a reference: the last 8 characters of the id, uppercased", %{conn: conn} do
    invoice = create_invoice(:open)
    ref = invoice.id |> String.slice(-8, 8) |> String.upcase()
    {:ok, view, _} = live(conn, ~p"/invoices/#{invoice.id}/pay")
    assert has_element?(view, "#invoice-reference", "Reference: #{ref}")
  end
end
