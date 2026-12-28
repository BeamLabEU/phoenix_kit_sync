defmodule PhoenixKitSync.Web.SyncChannel do
  @moduledoc """
  Channel for DB Sync protocol messages.

  Handles communication between sender and receiver sites during
  a data sync session.

  ## Architecture

  The SENDER site hosts this channel (has data to share).
  The RECEIVER connects via WebSocket to pull data.

  **Data Flow:**
  1. Receiver's WebSocketClient connects to this channel
  2. Receiver sends requests (e.g., "request:tables")
  3. Channel handles request by querying local database
  4. Channel sends response back to Receiver

  ## Protocol Messages

  ### From Receiver (requests)
  - `request:capabilities` - Get server capabilities/version
  - `request:tables` - Request list of available tables
  - `request:schema` - Request table schema
  - `request:count` - Request record count for table
  - `request:records` - Request paginated records, by `offset` or by
    `after` (the `next_after` of the reply before)

  ### To Receiver (responses)
  - `response:capabilities` - Server capabilities
  - `response:tables` - List of available tables
  - `response:schema` - Table schema details
  - `response:count` - Record count
  - `response:records` - Paginated records, with `next_after` when the
    table's key has a cursor
  - `response:error` - Error response
  """

  use Phoenix.Channel
  require Logger

  alias PhoenixKitSync
  alias PhoenixKitSync.DataExporter
  alias PhoenixKitSync.Errors
  alias PhoenixKitSync.Params
  alias PhoenixKitSync.PullCursor
  alias PhoenixKitSync.SchemaInspector
  alias PhoenixKitSync.SessionStore

  @impl true
  def join("transfer:" <> code, _params, socket) do
    # Verify the code matches the socket's session
    if socket.assigns.session_code == code do
      join_session(code, socket)
    else
      Logger.warning("Sync: Channel join refused - topic does not match the socket's session")

      {:error, %{reason: "code_mismatch"}}
    end
  end

  defp join_session(code, socket) do
    # Update session with channel PID so sender's LiveView can track
    case PhoenixKitSync.update_session(code, %{channel_pid: self()}) do
      {:ok, _session} ->
        # Notify the sender's LiveView that a receiver has joined
        send_to_sender(socket.assigns.session, {:receiver_joined, self()})

        Logger.info("Sync: Receiver joined channel")
        {:ok, socket}

      {:error, :not_found} ->
        Logger.warning("Sync: Channel join refused - the session has ended")

        {:error, %{reason: "invalid_code"}}
    end
  end

  # ===========================================
  # INCOMING REQUESTS FROM RECEIVER
  # ===========================================

  @impl true
  def handle_in(event, payload, socket) do
    case SessionStore.get(socket.assigns.session_code) do
      {:ok, %{direction: :send, owner_pid: owner}} ->
        if Process.alive?(owner),
          do: handle_request(event, payload, socket),
          else: refuse_session(payload, socket)

      _ ->
        refuse_session(payload, socket)
    end
  end

  defp refuse_session(payload, socket) do
    push(socket, "response:error", %{
      error: Errors.message(:invalid_code),
      ref: if(is_map(payload), do: payload["ref"])
    })

    {:noreply, socket}
  end

  defp handle_request("request:capabilities", %{"ref" => ref}, socket) do
    Logger.debug("Sync.Channel: Capabilities requested")

    capabilities = %{
      version: "1.0.0",
      phoenix_kit_version: Application.spec(:phoenix_kit_sync, :vsn) |> to_string(),
      features: ["list_tables", "get_schema", "fetch_records"]
    }

    push(socket, "response:capabilities", %{capabilities: capabilities, ref: ref})
    {:noreply, socket}
  end

  defp handle_request("request:tables", %{"ref" => ref}, socket) do
    Logger.debug("Sync.Channel: Tables requested")

    case SchemaInspector.list_tables() do
      {:ok, tables} ->
        push(socket, "response:tables", %{tables: tables, ref: ref})

      {:error, reason} ->
        push(socket, "response:error", %{
          error: Errors.public_message(reason),
          ref: ref
        })
    end

    {:noreply, socket}
  end

  defp handle_request("request:schema", %{"table" => table, "ref" => ref}, socket)
       when is_binary(table) and is_binary(ref) do
    Logger.info("Sync.Channel: Schema requested for #{table}")

    case SchemaInspector.get_schema(table) do
      {:ok, schema} ->
        Logger.info("Sync.Channel: Schema found for #{table}, columns: #{length(schema.columns)}")

        push(socket, "response:schema", %{schema: schema, ref: ref})

      {:error, :not_found} ->
        Logger.warning("Sync.Channel: Table not found: #{table}")
        push(socket, "response:error", %{error: "Table not found: #{table}", ref: ref})

      {:error, reason} ->
        Logger.error("Sync.Channel: Failed to get schema for #{table}: #{inspect(reason)}")

        push(socket, "response:error", %{
          error: Errors.public_message(reason),
          ref: ref
        })
    end

    {:noreply, socket}
  end

  defp handle_request("request:count", %{"table" => table, "ref" => ref}, socket)
       when is_binary(table) and is_binary(ref) do
    Logger.debug("Sync.Channel: Count requested for #{table}")

    case DataExporter.get_count(table) do
      {:ok, count} ->
        push(socket, "response:count", %{count: count, ref: ref})

      {:error, reason} ->
        push(socket, "response:error", %{
          error: Errors.public_message(reason),
          ref: ref
        })
    end

    {:noreply, socket}
  end

  defp handle_request("request:records", payload, socket) do
    # Payload comes from the (potentially malicious) WebSocket peer —
    # never `Map.fetch!` on attacker-controlled keys, that crashes the
    # channel and triggers a reconnect storm. Match-and-validate first.
    case payload do
      %{"table" => table, "ref" => ref}
      when is_binary(table) and is_binary(ref) ->
        # The peer's numbers: anything but a whole number in range falls
        # back, so a bad value cannot reach the query.
        offset = Params.bounded_int(payload["offset"], 0, 0, Params.max_offset())
        limit = Params.bounded_int(payload["limit"], 100, 1, DataExporter.max_limit())

        Logger.debug(
          "Sync.Channel: Records requested for #{table} (offset: #{offset}, limit: #{limit})"
        )

        push_records(socket, table, ref, payload, offset, limit)

        {:noreply, socket}

      _ ->
        Logger.warning("Sync.Channel: request:records missing/invalid required fields")

        {:reply, {:error, %{reason: "missing_fields"}}, socket}
    end
  end

  defp handle_request(event, _payload, socket) do
    Logger.warning("Sync: Unknown event #{event}")
    {:reply, {:error, %{message: "Unknown event: #{event}"}}, socket}
  end

  # ===========================================
  # HANDLE INFO (from Sender's LiveView)
  # ===========================================

  @impl true
  def handle_info({:sync, :disconnect}, socket) do
    {:stop, :normal, socket}
  end

  def handle_info(_msg, socket) do
    {:noreply, socket}
  end

  # ===========================================
  # TERMINATE
  # ===========================================

  @impl true
  def terminate(reason, socket) do
    Logger.info("Sync: Channel terminated, reason: #{inspect(reason)}")

    # Notify the sender's LiveView that receiver has disconnected (with PID for multi-receiver support)
    send_to_sender(socket.assigns.session, {:receiver_disconnected, self()})

    :ok
  end

  # ===========================================
  # PRIVATE FUNCTIONS
  # ===========================================

  # A receiver that pages by key sends the position the page before
  # answered ("after"); one that does not sends an offset alone.
  defp push_records(socket, table, ref, payload, offset, limit) do
    with {:ok, position} <- PullCursor.from_params(payload),
         {:ok, %{records: records, next_after: next_after}} <-
           DataExporter.fetch_page(table, offset: offset, limit: limit, after: position) do
      reply = %{records: records, offset: offset, has_more: length(records) == limit, ref: ref}

      # Only added, never nil: a receiver from before it pages by offset.
      reply = if next_after, do: Map.put(reply, :next_after, next_after), else: reply
      push(socket, "response:records", reply)
    else
      {:error, reason} ->
        push(socket, "response:error", %{
          error: Errors.public_message(reason),
          ref: ref
        })
    end
  end

  defp send_to_sender(%{owner_pid: pid}, message) when is_pid(pid) do
    if Process.alive?(pid) do
      send(pid, {:sync, message})
    end
  end

  defp send_to_sender(_session, _message), do: :ok
end
