defmodule MusicStudio.Billing.PaymentProvider do
  @moduledoc "Card-payment provider seam: real Stripe in prod, `FakeProvider` in dev/test."
  alias MusicStudio.Billing.Invoice

  @callback create_checkout_session(Invoice.t(), keyword()) ::
              {:ok, %{id: String.t(), url: String.t()}} | {:error, term()}
end
