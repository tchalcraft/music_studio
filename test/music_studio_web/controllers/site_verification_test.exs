defmodule MusicStudioWeb.SiteVerificationTest do
  use MusicStudioWeb.ConnCase, async: true

  test "serves the Google Search Console verification file from the site root", %{conn: conn} do
    conn = get(conn, "/google38b9da1631de89c6.html")

    assert response(conn, 200) == "google-site-verification: google38b9da1631de89c6.html"
  end
end
