defmodule PhoenixKitSync.Web.ReceiverRequestErrorTest do
  use PhoenixKitSync.LiveCase

  # A request the sender could not answer reaches the page as
  # `{:request_error, what, reason}`; the reason may be this site's own atom.
  for {what, request} <- [{"the table list", :tables}, {"a schema", {:schema, "items"}}] do
    test "a failed request for #{what} words its reason", %{conn: conn} do
      conn = put_test_scope(conn, fake_scope())
      {:ok, view, _html} = live(conn, "/en/admin/sync/receive")

      send(
        view.pid,
        {:sync_client, {:request_error, unquote(Macro.escape(request)), :invalid_response}}
      )

      html = render(view)
      assert html =~ "Invalid response from remote site"
      refute html =~ "invalid_response"
    end
  end
end
