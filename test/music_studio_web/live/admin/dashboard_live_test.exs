defmodule MusicStudioWeb.Admin.DashboardLiveTest do
  use MusicStudioWeb.ConnCase

  import Phoenix.LiveViewTest

  defp authed(conn),
    do:
      put_req_header(
        conn,
        "authorization",
        Plug.BasicAuth.encode_basic_auth("admin", "test-admin-password")
      )

  test "rejects anonymous visitors", %{conn: conn} do
    conn = get(conn, ~p"/admin")
    assert conn.status == 401
  end

  test "rejects wrong credentials", %{conn: conn} do
    conn =
      conn
      |> put_req_header("authorization", Plug.BasicAuth.encode_basic_auth("admin", "nope"))
      |> get(~p"/admin")

    assert conn.status == 401
  end

  test "shows the studio admin to the signed-in admin, naming the actor", %{conn: conn} do
    {:ok, view, _html} = conn |> authed() |> live(~p"/admin")
    assert has_element?(view, "#admin-dashboard h1", "Studio admin")
    assert has_element?(view, "#admin-actor", "admin:admin")
  end
end
