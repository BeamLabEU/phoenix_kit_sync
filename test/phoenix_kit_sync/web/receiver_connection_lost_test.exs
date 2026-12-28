defmodule PhoenixKitSync.Web.ReceiverConnectionLostTest do
  @moduledoc """
  What the Receive page keeps when its socket closes. The callbacks are called
  on a bare socket, so no database is needed.
  """
  use ExUnit.Case, async: true

  alias Phoenix.LiveView.Socket
  alias PhoenixKitSync.Web.Receiver

  defp transferring(progress_status) do
    %Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        step: :connected,
        connecting: false,
        connected: true,
        error_message: nil,
        ws_client: self(),
        connection_status: nil,
        tables: [%{"name" => "items"}],
        selected_tables: MapSet.new(["items"]),
        loading_tables: false,
        loading_schema: true,
        loading_preview: true,
        transferring: true,
        pending_schemas: ["items"],
        transfer_progress: %{
          status: progress_status,
          current_table: "items",
          tables_pending: ["items"],
          tables_fetched: [],
          tables_done: 0,
          total_tables: 1,
          records_fetched: 100,
          jobs_queued: 1,
          pending_fetch: {"items", 100}
        }
      }
    }
  end

  # A page that reconnects with a new code must offer its tables again, not
  # the progress of a transfer whose answers can no longer come.
  for message <- [
        :disconnected,
        {:disconnected, :offline},
        {:terminated, :offline},
        :channel_closed
      ] do
    test "#{inspect(message)} ends the transfer that was running" do
      {:noreply, socket} =
        Receiver.handle_info({:sync_client, unquote(message)}, transferring(:fetching))

      assert %{
               connected: false,
               ws_client: nil,
               step: :enter_credentials,
               transferring: false,
               transfer_progress: nil,
               pending_schemas: [],
               loading_schema: false,
               loading_preview: false
             } = socket.assigns
    end
  end

  test "the page's own Disconnect ends the transfer that was running" do
    socket = put_in(transferring(:fetching).assigns.ws_client, nil)

    {:noreply, socket} = Receiver.handle_event("disconnect", %{}, socket)

    refute socket.assigns.transferring
    assert socket.assigns.transfer_progress == nil
  end

  test "a transfer about to start when the socket closed does not start" do
    {:noreply, socket} =
      Receiver.handle_info({:sync_client, {:disconnected, :offline}}, transferring(:starting))

    assert {:noreply, ^socket} = Receiver.handle_info(:execute_transfer, socket)
  end

  test "a connection lost while transferring says so in a flash, not on the form" do
    {:noreply, socket} =
      Receiver.handle_info({:sync_client, {:disconnected, :offline}}, transferring(:fetching))

    assert socket.assigns.flash["info"] == "Connection closed"
    assert socket.assigns.error_message == nil
  end
end
