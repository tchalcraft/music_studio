defmodule MusicStudioWeb.Prices do
  @moduledoc """
  Formats catalog prices for public pages, so the homepage rates, the piano page and the
  JSON-LD `priceRange` all read the same rate card.
  """

  @doc "Formats cents as whole dollars (`$70`); cents only when non-zero (`$37.50`)."
  def dollars(cents) when rem(cents, 100) == 0, do: "$#{div(cents, 100)}"
  def dollars(cents), do: "$#{:erlang.float_to_binary(cents / 100, decimals: 2)}"

  @doc """
  The `priceRange` for a list of offerings: `"$35–$70"`, `"$50"` when every price is the
  same, or `nil` when there are no offerings.
  """
  def price_range([]), do: nil

  def price_range(offerings) do
    {min, max} = offerings |> Enum.map(& &1.price_cents) |> Enum.min_max()
    if min == max, do: dollars(min), else: dollars(min) <> "–" <> dollars(max)
  end
end
