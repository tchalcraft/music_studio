defmodule MusicStudioWeb.SitemapController do
  @moduledoc """
  Serves `/sitemap-pages.xml`: the hand-built public LiveView pages. Beacon serves its own
  `/sitemap.xml` for CMS pages; this one covers what Beacon doesn't know about.
  """
  use MusicStudioWeb, :controller

  alias MusicStudioWeb.SEO

  # Public, indexable pages. Token and id pages (/book/manage/:token, /invoices/:id/pay)
  # and /admin are deliberately absent.
  @paths ["/", "/book", "/piano-lessons"]

  def pages(conn, _params) do
    urls = Enum.map(@paths, &SEO.canonical_url/1)

    conn
    |> put_resp_content_type("application/xml")
    |> put_resp_header("cache-control", "public, max-age=3600")
    |> send_resp(200, render_xml(urls))
  end

  defp render_xml(urls) do
    entries = Enum.map_join(urls, "\n", &"  <url><loc>#{xml_escape(&1)}</loc></url>")

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
    #{entries}
    </urlset>
    """
  end

  defp xml_escape(text),
    do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
