// Google tag glue. The root layout loads gtag only when a GA4/Ads id is configured; with
// none, window.gtag is undefined and everything here is a no-op.
//
// Pages are tracked manually (send_page_view: false), so live navigation counts too. The
// server pushes "track" events from its success branches (MusicStudioWeb.Tracking), which
// LiveView re-dispatches as window "phx:track" events. Params are already allowlisted
// server-side; only the redacted page location (see redactedLocation) is added here.

const meta = () => document.querySelector("meta[name='google-tags']")

const adsTarget = (eventName) => {
  const el = meta()
  if (!el) return null
  const id = el.dataset.adsId
  const label = {
    booking_confirmed: el.dataset.adsBookingLabel,
    enquiry_submitted: el.dataset.adsEnquiryLabel,
  }[eventName]
  return id && label ? `${id}/${label}` : null
}

// Never send the full query string or hash: URLs can carry tokens or session ids. Keep
// only the ad-click ids and UTM tags, in their original order, because GA4 attributes a
// session to its campaign from page_location's query. MusicStudioWeb.Tracking applies
// the same allowlist (campaign_params/0) to the config calls in the inline script.
const CAMPAIGN_PARAMS = [
  "gclid",
  "gbraid",
  "wbraid",
  "utm_source",
  "utm_medium",
  "utm_campaign",
  "utm_term",
  "utm_content",
]

const redactedLocation = () => {
  const kept = new URLSearchParams()
  new URLSearchParams(window.location.search).forEach((value, key) => {
    if (CAMPAIGN_PARAMS.includes(key)) kept.append(key, value)
  })
  const query = kept.toString()
  return window.location.origin + window.location.pathname + (query ? `?${query}` : "")
}

// Event-level page_location/page_path override the ones pinned in gtag('config') at
// first load, so a booking made after live navigation is attributed to the page it
// happened on (e.g. /book), not the landing page.
const currentPage = () => ({
  page_location: redactedLocation(),
  page_path: window.location.pathname,
})

export function trackEvent(name, params = {}) {
  if (typeof window.gtag !== "function") return
  const page = currentPage()
  window.gtag("event", name, {...params, ...page})

  const sendTo = adsTarget(name)
  if (sendTo) {
    const conversion = {send_to: sendTo, ...page}
    if (params.value != null) {
      conversion.value = params.value
      conversion.currency = params.currency
    }
    window.gtag("event", "conversion", conversion)
  }
}

// A live redirect fires "redirect" then "initial" (new root view join), and a socket
// reconnect re-fires "initial"; only send a page_view when the location actually changed.
let lastPageLocation = null

export function trackPageView() {
  if (typeof window.gtag !== "function") return
  const page = currentPage()
  if (page.page_location === lastPageLocation) return
  lastPageLocation = page.page_location
  window.gtag("event", "page_view", {...page, page_title: document.title})
}

export function initTracking() {
  // kind is "initial" (first load), "patch", or "redirect" (live navigation); skip
  // form-submit "element" kinds.
  window.addEventListener("phx:page-loading-stop", (e) => {
    const kind = e.detail && e.detail.kind
    if (kind === "initial" || kind === "patch" || kind === "redirect") trackPageView()
  })

  window.addEventListener("phx:track", (e) => {
    const {event, params} = e.detail || {}
    if (event) trackEvent(event, params)
  })
}
