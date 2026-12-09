defmodule MusicStudio.Billing.CheckoutTest do
  use MusicStudio.DataCase, async: true

  import ExUnit.CaptureLog

  alias MusicStudio.Analytics
  alias MusicStudio.Audit.Event
  alias MusicStudio.Billing
  alias MusicStudio.Billing.Checkout
  alias MusicStudio.Billing.Payment
  alias MusicStudio.Teaching

  defp open_invoice(_ctx) do
    {:ok, guardian} = Teaching.create_guardian(%{first_name: "Pat", last_name: "Payer"})

    {:ok, invoice} =
      Billing.create_invoice(%{
        guardian_id: guardian.id,
        status: :open,
        currency: "CAD",
        subtotal_cents: 6000,
        total_cents: 6000,
        issued_on: Date.utc_today()
      })

    %{guardian: guardian, invoice: invoice}
  end

  defp session_for(invoice, overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "cs_test_#{System.unique_integer([:positive])}",
        "client_reference_id" => invoice.id,
        "amount_total" => 6000,
        "currency" => "cad",
        "payment_status" => "paid",
        "livemode" => false,
        "payment_intent" => "pi_test_1",
        "total_details" => %{"amount_tax" => 0}
      },
      overrides
    )
  end

  describe "fulfill_session/1" do
    setup :open_invoice

    test "records a Stripe payment and marks the invoice paid", %{invoice: invoice} do
      session = session_for(invoice)

      assert {:ok, %Payment{} = payment} = Checkout.fulfill_session(session)
      assert payment.method == :stripe
      assert payment.amount_cents == 6000
      assert payment.currency == "CAD"
      assert payment.stripe_checkout_session_id == session["id"]
      assert payment.stripe_payment_intent_id == "pi_test_1"
      assert payment.reference == "pi_test_1"

      reloaded = Billing.get_invoice!(invoice.id)
      assert reloaded.status == :paid
      assert reloaded.tax_cents == 0
      assert reloaded.total_cents == 6000
    end

    test "records an analytics event", %{invoice: invoice} do
      assert {:ok, _payment} = Checkout.fulfill_session(session_for(invoice))

      events = Analytics.list_events_for("invoice", invoice.id)
      paid_event = Enum.find(events, fn e -> e.verb == "invoice_paid" end)
      assert paid_event != nil
      assert paid_event.metadata["method"] == "stripe"
    end

    test "writes exactly one invoice.paid audit row", %{invoice: invoice} do
      assert {:ok, payment} = Checkout.fulfill_session(session_for(invoice))

      assert [event] = Repo.all(from e in Event, where: e.action == "invoice.paid")
      assert event.actor == "stripe"
      assert event.subject_type == "invoice"
      assert event.subject_id == invoice.id
      assert event.changes["status"] == ["open", "paid"]
      assert event.changes["payment_id"] == payment.id
      assert event.changes["amount_cents"] == 6000
    end

    test "logs a warning when the paid amount differs from the invoice total", %{
      invoice: invoice
    } do
      log =
        capture_log([level: :warning], fn ->
          assert {:ok, %Payment{}} =
                   Checkout.fulfill_session(session_for(invoice, %{"amount_total" => 5500}))
        end)

      assert log =~ invoice.id
      assert log =~ "6000"
      assert log =~ "5500"
    end

    test "is idempotent on the checkout session id", %{invoice: invoice} do
      session = session_for(invoice)

      assert {:ok, %Payment{}} = Checkout.fulfill_session(session)
      assert {:ok, :already_fulfilled} = Checkout.fulfill_session(session)

      assert length(Billing.list_payments()) == 1
    end

    test "falls back to metadata[invoice_id] when client_reference_id is absent", %{
      invoice: invoice
    } do
      session =
        session_for(invoice, %{
          "client_reference_id" => nil,
          "metadata" => %{"invoice_id" => invoice.id}
        })

      assert {:ok, %Payment{}} = Checkout.fulfill_session(session)
      assert Billing.get_invoice!(invoice.id).status == :paid
    end
  end

  describe "fulfill_session/1 guards" do
    setup :open_invoice

    for {field, value, reason} <- [
          {"payment_status", "unpaid", :not_paid},
          {"currency", "usd", :currency_mismatch},
          {"livemode", true, :livemode_mismatch}
        ] do
      test "refuses a session with #{field}=#{inspect(value)}", %{invoice: invoice} do
        s = session_for(invoice, %{unquote(field) => unquote(value)})
        assert {:error, unquote(reason)} = Checkout.fulfill_session(s)
        assert Repo.aggregate(Payment, :count) == 0
        assert Billing.get_invoice!(invoice.id).status == :open
      end
    end

    test "refuses to fulfill a draft, void or already-paid invoice" do
      for status <- [:draft, :void, :paid] do
        {:ok, inv} =
          Billing.create_invoice(%{
            status: status,
            currency: "CAD",
            subtotal_cents: 100,
            total_cents: 100
          })

        assert {:error, :invoice_not_payable} =
                 Checkout.fulfill_session(session_for(inv, %{"amount_total" => 100}))

        assert Billing.get_invoice!(inv.id).status == status
      end

      assert Repo.aggregate(Payment, :count) == 0
    end

    test "fulfills an overdue invoice" do
      {:ok, inv} =
        Billing.create_invoice(%{
          status: :overdue,
          currency: "CAD",
          subtotal_cents: 100,
          total_cents: 100
        })

      assert {:ok, %Payment{}} =
               Checkout.fulfill_session(session_for(inv, %{"amount_total" => 100}))
    end
  end

  describe "fulfill_session/1 error paths" do
    test "returns :invoice_not_found for an unknown invoice" do
      session = %{
        "id" => "cs_test_missing",
        "client_reference_id" => Ecto.UUID.generate(),
        "amount_total" => 1000,
        "currency" => "cad",
        "payment_status" => "paid",
        "livemode" => false,
        "payment_intent" => "pi_x",
        "total_details" => %{"amount_tax" => 0}
      }

      assert {:error, :invoice_not_found} = Checkout.fulfill_session(session)
    end

    test "returns :missing_invoice_reference when no invoice id is present" do
      session = %{
        "id" => "cs_test_noref",
        "amount_total" => 1000,
        "currency" => "cad",
        "payment_status" => "paid",
        "livemode" => false
      }

      assert {:error, :missing_invoice_reference} = Checkout.fulfill_session(session)
    end
  end
end
