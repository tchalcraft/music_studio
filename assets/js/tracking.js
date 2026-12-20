// Google tag glue. The root layout loads gtag only when a GA4/Ads id is configured; with
// none, window.gtag is undefined and everything here is a no-op.
//
// Pages are tracked manually (send_page_view: false), so live navigation counts too. The
// server pushes "track" events from its success branches (MusicStudioWeb.Tracking), which
// LiveView re-dispatches as window "phx:track" events. Params are already allowlisted
// server-side; nothing about the visitor is added here.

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

export function trackEvent(name, params = {}) {
  if (typeof window.gtag !== "function") return
  window.gtag("event", name, params)

  const sendTo = adsTarget(name)
  if (sendTo) {
    const conversion = {send_to: sendTo}
    if (params.value != null) {
      conversion.value = params.value
      conversion.currency = params.currency
    }
    window.gtag("event", "conversion", conversion)
  }
}

export function trackPageView() {
  if (typeof window.gtag !== "function") return
  window.gtag("event", "page_view", {
    page_location: window.location.href,
    page_path: window.location.pathname,
    page_title: document.title,
  })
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
