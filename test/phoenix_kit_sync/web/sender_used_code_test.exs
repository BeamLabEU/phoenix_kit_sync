defmodule PhoenixKitSync.Web.SenderUsedCodeTest do
  @moduledoc """
  A receiver that uses the code and leaves before it joins: the code admits
  nobody else, so the Send page must not go on waiting on it. The callbacks
  are called on a bare socket, so no database is needed.
  """
  use ExUnit.Case, async: false

  alias Phoenix.LiveView.Socket
  alias PhoenixKitSync.Web.Sender
  alias PhoenixKitSync.Web.SyncWebsock

  # The test process stands in for the page and for the receiver's socket.
  defp waiting_page do
    {:ok, session} = PhoenixKitSync.create_session(:send)

    socket = %Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        step: :waiting_for_receiver,
        session: session,
        receivers: %{},
        connection_status: nil
      }
    }

    {session, socket}
  end

  defp open_socket(session) do
    {:ok, claimed} = PhoenixKitSync.validate_code(session.code)
    SyncWebsock.init(auth_type: :session, code: session.code, session: claimed)
  end

  test "a socket is on its session before it joins" do
    {session, _socket} = waiting_page()
    {:ok, %{joined: false}} = open_socket(session)

    me = self()
    assert {:ok, %{channel_pid: ^me}} = PhoenixKitSync.get_session(session.code)
  end

  test "its goodbye takes the page back to the start" do
    {session, socket} = waiting_page()
    {:ok, state} = open_socket(session)

    :ok = SyncWebsock.terminate(:remote, state)
    assert_receive {:sync, {:receiver_disconnected, _pid}} = goodbye
    {:noreply, socket} = Sender.handle_info(goodbye, socket)

    assert %{session: nil, step: :generate_code} = socket.assigns
    assert socket.assigns.flash["info"] == "Receiver disconnected"
    assert {:error, :not_found} = PhoenixKitSync.get_session(session.code)
  end

  test "the goodbye of a socket that is not this session's changes nothing" do
    {session, socket} = waiting_page()
    {:ok, _state} = open_socket(session)
    stranger = spawn(fn -> :ok end)

    {:noreply, after_goodbye} =
      Sender.handle_info({:sync, {:receiver_disconnected, stranger}}, socket)

    assert after_goodbye == socket
    assert {:ok, _session} = PhoenixKitSync.get_session(session.code)
  end
end
