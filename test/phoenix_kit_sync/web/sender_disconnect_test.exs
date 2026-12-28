defmodule PhoenixKitSync.Web.SenderDisconnectTest do
  @moduledoc """
  Ending a receiver's access from the Send page, over a real socket: the
  receiver gets no more data and its code does not let it back in.
  """
  use PhoenixKitSync.LiveCase

  alias PhoenixKitSync.SyncableTable
  alias PhoenixKitSync.WebSocketClient

  setup %{conn: conn} do
    PhoenixKitSync.enable_system()
    # The clients are linked to the test process and end when the server closes.
    Process.flag(:trap_exit, true)
    SyncableTable.insert!()

    {:ok, conn: put_test_scope(conn, fake_scope())}
  end

  defp url,
    do: "http://localhost:#{Application.fetch_env!(:phoenix_kit_sync, :test_endpoint_port)}"

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # A Send page with a generated code and a receiver joined to it.
  defp connected_sender(conn) do
    {:ok, view, _html} = live(conn, "/en/admin/sync/send")
    render_click(view, "generate_code")
    code = assigns(view).session.code

    {:ok, client} = WebSocketClient.start_link(url: url(), code: code, caller: self())
    assert_receive {:sync_client, :connected}, 5_000

    [{socket_pid, %{token: token}}] = Map.to_list(assigns(view).receivers)

    %{view: view, code: code, client: client, socket_pid: socket_pid, token: token}
  end

  defp read(client) do
    WebSocketClient.request_records(client, SyncableTable.name(), limit: 10)
  end

  # The socket is gone once this returns, and what it told the page on the way
  # out is in the page's mailbox.
  defp assert_closed(client, socket_pid) do
    ref = Process.monitor(socket_pid)
    read(client)

    assert_receive {:sync_client, message}, 5_000
    assert {:disconnected, _reason} = message
    assert_receive {:DOWN, ^ref, :process, ^socket_pid, _reason}, 5_000
    refute_receive {:sync_client, {:records, _table, _result}}, 200
  end

  defp assert_no_way_back(code) do
    assert {:error, :offline} =
             WebSocketClient.start_link(url: url(), code: code, caller: self())
  end

  defp wait_until(fun, attempts \\ 200) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met")
      true -> Process.sleep(10) && wait_until(fun, attempts - 1)
    end
  end

  test "a connected receiver reads data", %{conn: conn} do
    %{client: client} = connected_sender(conn)

    read(client)

    assert_receive {:sync_client, {:records, _table, %{records: [_ | _]}}}, 5_000
  end

  test "disconnecting a receiver ends its access", %{conn: conn} do
    %{view: view, code: code, client: client, socket_pid: socket_pid, token: token} =
      connected_sender(conn)

    render_click(view, "disconnect_receiver", %{"token" => token})

    assert_closed(client, socket_pid)
    assert_no_way_back(code)

    html = render(view)
    assert html =~ "Generate Connection Code"
    refute html =~ code
    # The socket's own goodbye does not replace what the admin was told.
    assert html =~ "Receiver disconnected"
    refute html =~ "A receiver disconnected"
  end

  for event <- ["cancel", "disconnect", "regenerate_code"] do
    test "#{event} closes the receiver's socket", %{conn: conn} do
      %{view: view, code: code, client: client, socket_pid: socket_pid} = connected_sender(conn)

      render_click(view, unquote(event))

      assert_closed(client, socket_pid)
      assert_no_way_back(code)
      refute render(view) =~ "A receiver disconnected"
    end
  end

  test "another page's receiver keeps its access", %{conn: conn} do
    first = connected_sender(conn)
    second = connected_sender(conn)

    render_click(first.view, "disconnect_receiver", %{"token" => first.token})
    assert_closed(first.client, first.socket_pid)

    read(second.client)
    assert_receive {:sync_client, {:records, _table, %{records: [_ | _]}}}, 5_000
  end

  test "a receiver that leaves by itself leaves the list", %{conn: conn} do
    %{view: view, client: client, socket_pid: socket_pid, token: token} = connected_sender(conn)
    ref = Process.monitor(socket_pid)

    WebSocketClient.disconnect(client)
    assert_receive {:DOWN, ^ref, :process, ^socket_pid, _reason}, 5_000

    wait_until(fn -> assigns(view).receivers == %{} end)
    html = render(view)
    assert html =~ "A receiver disconnected"
    refute html =~ token
  end

  test "disconnecting a receiver whose process is gone leaves the page up", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/en/admin/sync/send")
    render_click(view, "generate_code")

    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    send(view.pid, {:sync, {:receiver_joined, pid}})
    [%{token: token}] = Map.values(assigns(view).receivers)

    html = render_click(view, "disconnect_receiver", %{"token" => token})

    assert html =~ "Generate Connection Code"
  end

  for {format, message} <- [
        {"with info", quote(do: {:receiver_joined, self(), %{}})},
        {"without info", quote(do: {:receiver_joined, self()})}
      ] do
    test "a join #{format} that arrives after Cancel is ignored", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/en/admin/sync/send")
      render_click(view, "generate_code")
      render_click(view, "cancel")

      send(view.pid, {:sync, unquote(message)})

      assert render(view) =~ "Generate Connection Code"
      assert assigns(view).receivers == %{}
    end
  end
end
