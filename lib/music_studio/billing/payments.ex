defmodule MusicStudio.Billing.Payments do
  @moduledoc """
  Which card-payment provider to use and whether card payment is offered at all. Card
  payment stays off in prod until Stripe is activated (`CARD_PAYMENTS_ENABLED=true`); until
  then the pay page shows Interac e-Transfer instructions.
  """
  def provider, do: config()[:provider] || MusicStudio.Billing.Stripe
  def card_payments_enabled?, do: config()[:card_payments_enabled] == true
  defp config, do: Application.get_env(:music_studio, :payments, [])
end
