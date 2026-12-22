defmodule MusicStudioWeb.Tracking do
  @moduledoc """
  Google tag (GA4 + Google Ads) plumbing and conversion events.

  Config: `config :music_studio, :google_tags, ga4_id: …, ads_id: …, ads_booking_label: …,
  ads_enquiry_label: …` (prod: `GA4_MEASUREMENT_ID`, `GOOGLE_ADS_ID`,
  `GOOGLE_ADS_BOOKING_LABEL`, `GOOGLE_ADS_ENQUIRY_LABEL`). With neither `ga4_id` nor
  `ads_id` set (dev/test) the root layout renders no Google script.

  `track/3` is the single allowlist for what leaves for Google. It pushes a `"track"`
  LiveView event that `assets/js/tracking.js` forwards to `gtag`. Params are built here
  from explicit keys only, so no name, email or phone can reach an analytics event.
  """
  use Phoenix.Component

  alias MusicStudio.Catalog

  # The only query params that may reach Google: ad-click ids and UTM tags, which GA4
  # reads from page_location to attribute a session. `assets/js/tracking.js` keeps the
  # same list (CAMPAIGN_PARAMS); a test checks the two match.
  @campaign_params ~w(gclid gbraid wbraid utm_source utm_medium utm_campaign utm_term utm_content)

  @cadences ~w(once weekly biweekly)

  @doc """
  Opts a LiveView into the Google tag. Call it in `mount/3`: `socket |> Tracking.enable()`.
  Pages are opt-in because the root layout is shared with pages whose URLs carry secrets
  (booking tokens, Stripe session ids, admin), which must never reach Google. The route
  must also sit in the router's `:public_tracked` live_session: the root layout only
  re-renders on a full page load, and crossing live_sessions forces one.
  """
  def enable(socket), do: Phoenix.Component.assign(socket, :google_tag, true)

  @doc "The configured tag ids as a map; every value is nil when unset."
  def tags do
    config = Application.get_env(:music_studio, :google_tags) || []

    Map.new([:ga4_id, :ads_id, :ads_booking_label, :ads_enquiry_label], fn key ->
      {key, presence(config[key])}
    end)
  end

  defp presence(""), do: nil
  defp presence(value), do: value

  @doc """
  Pushes the conversion event to the client. Call only from a success branch.

  * `:booking_confirmed` takes `instrument`, `lesson_length_min` and `cadence`
    (`"once" | "weekly" | "biweekly"`; any other value drops the key); adds the
    per-lesson `value` (CAD) from the matching active offering, or omits
    `value`/`currency` when none is found.
  * `:enquiry_submitted` takes `instrument` only.
  """
  def track(socket, :booking_confirmed, %{} = attrs) do
    params =
      %{instrument: attrs.instrument, lesson_length_min: attrs.lesson_length_min}
      |> put_cadence(attrs.cadence)
      |> put_value(attrs.lesson_length_min)

    push(socket, "booking_confirmed", params)
  end

  def track(socket, :enquiry_submitted, %{} = attrs),
    do: push(socket, "enquiry_submitted", %{instrument: attrs.instrument})

  defp push(socket, event, params),
    do: Phoenix.LiveView.push_event(socket, "track", %{event: event, params: params})

  # Only a known cadence leaves for Google; anything else drops the key.
  defp put_cadence(params, cadence) when cadence in @cadences,
    do: Map.put(params, :cadence, cadence)

  defp put_cadence(params, _cadence), do: params

  defp put_value(params, minutes) do
    offering =
      Enum.find(Catalog.list_offerings(), &(&1.active and &1.duration_minutes == minutes))

    case offering do
      %{price_cents: cents} when is_integer(cents) and cents > 0 ->
        Map.merge(params, %{value: cents / 100, currency: "CAD"})

      _ ->
        params
    end
  end

  @doc "The query params `page_location` may keep (ad-click ids and UTM tags), in order."
  def campaign_params, do: @campaign_params

  @doc """
  The gtag loader and config, rendered only when the page opted in (`enable/1`) and an id
  is set. Nothing about the visitor is interpolated: just the operator's ids. The config
  calls pin `page_location` to origin + path + only the `campaign_params/0` in the query
  (no hash), so automatic hits never carry a token or session id. Both configs set
  `send_page_view: false`: `assets/js/tracking.js` sends page views itself.
  """
  attr :enabled, :boolean, default: false

  def google_tag(assigns) do
    tags = tags()
    primary = assigns.enabled && (tags.ga4_id || tags.ads_id)

    assigns =
      assigns
      |> assign(:tags, tags)
      |> assign(:primary, primary)
      |> assign(:script, primary && inline_script(tags))

    ~H"""
    <%= if @primary do %>
      <meta
        name="google-tags"
        data-ads-id={@tags.ads_id}
        data-ads-booking-label={@tags.ads_booking_label}
        data-ads-enquiry-label={@tags.ads_enquiry_label}
      />
      <script async src={"https://www.googletagmanager.com/gtag/js?id=" <> @primary}>
      </script>
      <script>
        <%= Phoenix.HTML.raw(@script) %>
      </script>
    <% end %>
    """
  end

  defp inline_script(tags) do
    page = "send_page_view: false, page_location: pageLocation, page_path: location.pathname"

    configs =
      [tags.ga4_id, tags.ads_id]
      |> Enum.filter(& &1)
      |> Enum.map(&"gtag('config', #{js(&1)}, {#{page}});")

    Enum.join(
      [
        "window.dataLayer = window.dataLayer || [];",
        "function gtag(){dataLayer.push(arguments);}",
        "gtag('js', new Date());",
        "(function () {",
        # Mirrors redactedLocation() in assets/js/tracking.js.
        "var keep = #{js(@campaign_params)}, kept = new URLSearchParams();",
        "new URLSearchParams(location.search).forEach(function (v, k) {",
        "if (keep.indexOf(k) !== -1) kept.append(k, v);",
        "});",
        "var query = kept.toString();",
        "var pageLocation = location.origin + location.pathname + (query ? '?' + query : '');"
      ] ++ configs ++ ["})();"],
      "\n"
    )
  end

  defp js(value), do: Jason.encode!(value, escape: :html_safe)
end
