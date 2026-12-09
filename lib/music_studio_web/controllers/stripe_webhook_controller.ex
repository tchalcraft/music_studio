defmodule MusicStudioWeb.StripeWebhookController do
  @moduledoc """
  Receives Stripe webhooks at `POST /webhooks/stripe`.

  Verifies the `Stripe-Signature` against the raw request body (cached by
  `MusicStudioWeb.CacheBodyReader`), then fulfills `checkout.session.completed` events.
  Returns 400 on a bad signature; 200 once an event is verified (so Stripe stops
  retrying), except transient fulfillment failures, which return 500 so Stripe retries.
  """
  use MusicStudioWeb, :controller

  require Logger

  alias MusicStudio.Audit
  alias MusicStudio.Billing.Checkout
  alias MusicStudio.Billing.Stripe

  # Permanent problems: retrying won't help, so ack with 200 (but log loudly).
  @permanent_errors [
    :invoice_not_found,
    :missing_invoice_reference,
    :missing_session_id,
    :not_paid,
    :currency_mismatch,
    :livemode_mismatch,
    :invoice_not_payable
  ]

  def handle(conn, _params) do
    payload = raw_body(conn)
    signature = conn |> get_req_header("stripe-signature") |> List.first() || ""

    case Stripe.construct_event(payload, signature) do
      {:ok, %{"type" => "checkout.session.completed", "data" => %{"object" => session}}} ->
        fulfill(conn, session)

      {:ok, %{"type" => type}} ->
        Logger.debug("Stripe webhook: ignoring event type #{type}")
        send_resp(conn, 200, "ignored")

      {:error, reason} ->
        Logger.warning("Stripe webhook rejected: #{inspect(reason)}")
        send_resp(conn, 400, "invalid signature")
    end
  end

  defp fulfill(conn, session) do
    case Checkout.fulfill_session(session) do
      {:ok, _result} ->
        send_resp(conn, 200, "ok")

      {:error, reason} when reason in @permanent_errors ->
        log_refused(reason, session)
        record_refusal(reason, session)
        send_resp(conn, 200, "ok")

      {:error, reason} ->
        Logger.error("Stripe fulfillment failed (#{inspect(reason)}): session #{session["id"]}")
        send_resp(conn, 500, "error")
    end
  end

  # Money may have moved even though we refuse to fulfill, so log the identifiers an owner
  # needs to refund or reconcile by hand. No customer email or other personal data.
  defp log_refused(reason, session) do
    Logger.error(
      "Stripe payment REFUSED (#{inspect(reason)}): session #{session["id"]} " <>
        "invoice_id=#{inspect(session["client_reference_id"])} " <>
        "amount_total=#{inspect(session["amount_total"])} currency=#{inspect(session["currency"])} " <>
        "payment_intent=#{inspect(session["payment_intent"])} livemode=#{inspect(session["livemode"])}"
    )
  end

  # Durable record of the refusal. A failure to write it must never turn the 200 into a
  # crash (Stripe would retry forever), so it is logged and swallowed.
  defp record_refusal(reason, session) do
    Audit.record!(%{
      actor: "stripe",
      action: "payment.refused",
      subject_type: "invoice",
      subject_id: uuid_or_nil(session["client_reference_id"]),
      reason: to_string(reason),
      changes: %{
        "amount_total" => session["amount_total"],
        "currency" => session["currency"],
        "payment_intent" => session["payment_intent"],
        "livemode" => session["livemode"],
        "session_id" => session["id"]
      }
    })
  rescue
    error ->
      Logger.error("Stripe refusal audit write failed: #{Exception.message(error)}")
  end

  defp uuid_or_nil(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp uuid_or_nil(_), do: nil

  # The raw body is cached as an iodata list (see CacheBodyReader) so signature
  # verification sees the exact bytes Stripe signed.
  defp raw_body(conn) do
    conn.assigns
    |> Map.get(:raw_body, [])
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end
end
