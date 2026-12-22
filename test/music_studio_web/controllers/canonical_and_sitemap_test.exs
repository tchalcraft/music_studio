defmodule MusicStudioWeb.CanonicalAndSitemapTest do
  use MusicStudioWeb.ConnCase

  @site "https://tristanchalcraftmusic.com"

  defp canonical(html) do
    case Regex.run(~r{<link[^>]*rel="canonical"[^>]*href="([^"]*)"}, html,
           capture: :all_but_first
         ) do
      [href] -> href
      nil -> nil
    end
  end

  for {path, expected} <- [
        {"/", "/"},
        {"/book", "/book"},
        {"/piano-lessons", "/piano-lessons"},
        {"/book?instrument=piano", "/book"}
      ] do
    test "#{path} has an absolute canonical URL", %{conn: conn} do
      html = conn |> get(unquote(path)) |> html_response(200)

      expected = unquote(expected)
      want = if expected == "/", do: @site, else: @site <> expected
      assert canonical(html) == want
      assert html =~ ~s(property="og:url" content="#{want}")
    end
  end

  describe "GET /sitemap-pages.xml" do
    test "lists the hand-built public pages as absolute URLs", %{conn: conn} do
      conn = get(conn, "/sitemap-pages.xml")
      body = response(conn, 200)

      assert [content_type] = get_resp_header(conn, "content-type")
      assert content_type =~ "application/xml"
      assert body =~ ~s(<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">)
      assert body =~ "<loc>#{@site}</loc>"
      assert body =~ "<loc>#{@site}/book</loc>"
      assert body =~ "<loc>#{@site}/piano-lessons</loc>"
    end
  end

  describe "Beacon's own sitemap" do
    test "still serves /sitemap.xml and is not shadowed", %{conn: conn} do
      conn = get(conn, "/sitemap.xml")
      body = response(conn, 200)

      assert body =~ "<urlset"
      refute body =~ "/piano-lessons"
    end
  end
end
