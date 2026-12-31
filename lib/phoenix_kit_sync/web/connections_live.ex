defmodule PhoenixKitSync.Web.ConnectionsLive do
  @moduledoc """
  LiveView for managing DB Sync permanent connections.

  Allows creating, editing, and managing persistent connections between
  PhoenixKit instances with access control settings.
  """

  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitSync.Gettext

  require Logger

  alias PhoenixKit.Settings
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKit.Utils.Format
  alias PhoenixKit.Utils.Number
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitSync
  alias PhoenixKitSync.Connection
  alias PhoenixKitSync.ConnectionNotifier
  alias PhoenixKitSync.Connections
  alias PhoenixKitSync.Errors
  alias PhoenixKitSync.SchemaInspector
  alias PhoenixKitWeb.Actor

  @impl true
  def mount(params, _session, socket) do
    locale = params["locale"] || "en"
    project_title = Settings.get_project_title()
    config = PhoenixKitSync.get_config()

    # Subscribe to connection updates. Topic name lives on `Connections`
    # so broadcast and subscribe sites can never drift.
    if connected?(socket) do
      pubsub = PhoenixKit.Config.pubsub_server()

      if pubsub do
        Phoenix.PubSub.subscribe(pubsub, Connections.pubsub_topic())
      end
    end

    socket =
      socket
      |> assign(:page_section, gettext("Sync"))
      |> assign(:page_section_path, Routes.path("/admin/sync", locale: locale))
      |> assign_trail(:list)
      |> assign(:project_title, project_title)
      |> assign(:current_locale, locale)
      |> assign(:current_path, Routes.path("/admin/sync/connections", locale: locale))
      |> assign(:config, config)
      |> assign(:view_mode, :list)
      |> assign(:selected_connection, nil)
      |> assign_form(nil)
      |> assign(:direction_filter, nil)
      |> assign(:sender_statuses, %{})
      |> maybe_load_connections()

    {:ok, socket}
  end

  # Iron Law: mount/3 fires twice (HTTP dead render + WebSocket connect).
  # Querying unconditionally doubles every navigation's DB load and — worse
  # here — fans out the async sender-status / receiver-verification HTTP
  # calls twice. Mirror history.ex:43: only load when the socket is live;
  # for the dead render seed empty assigns so render/1 doesn't crash on
  # missing keys.
  defp maybe_load_connections(socket) do
    if connected?(socket) do
      load_connections(socket)
    else
      socket
      |> assign(:sender_connections, [])
      |> assign(:receiver_connections, [])
    end
  end

  @impl true
  def handle_params(params, _url, socket) do
    action = params["action"]
    id = params["id"]

    socket =
      if action == "sync",
        do: socket,
        else: socket |> assign(:sync_in_progress, false) |> assign(:sync_progress, nil)

    socket = handle_action(socket, action, id, params)
    {:noreply, socket}
  end

  defp handle_action(socket, "new", _id, _params) do
    changeset = Connection.changeset(%Connection{}, %{"direction" => "sender"})

    socket
    |> assign(:view_mode, :new)
    |> assign_form(changeset)
    |> assign_trail(:new)
  end

  # Iron Law (F1'): handle_params/3 fires on both the dead render and the
  # connected phase. Each of these branches queries the DB via
  # Connections.get_connection/1 (and the nil branch then fans out
  # load_connections). Gate the whole dispatch on connected?(socket) so
  # dead render is a no-op — mount/3 already seeded safe list-view assigns
  # via maybe_load_connections/1, and the connected phase re-fires
  # handle_params and resolves the action. Mirrors the F1 fix for mount.
  defp handle_action(socket, action, id, _params)
       when action in ["show", "edit", "sync"] and not is_nil(id) do
    if connected?(socket) do
      dispatch_resource_action(socket, action, id)
    else
      socket
    end
  end

  defp handle_action(socket, _action, _id, params) do
    socket
    |> assign(:sync_password, nil)
    |> assign(:view_mode, :list)
    |> assign(:selected_connection, nil)
    |> assign_form(nil)
    |> assign(:direction_filter, params["direction"])
    |> assign_trail(:list)
    |> maybe_load_connections()
  end

  defp dispatch_resource_action(socket, "show", id),
    do: handle_connection_action(socket, id, :show)

  defp dispatch_resource_action(socket, "edit", id),
    do: handle_connection_action(socket, id, :edit)

  defp dispatch_resource_action(socket, "sync", id),
    do: handle_sync_action(socket, id)

  defp handle_connection_action(socket, id, mode) do
    case Connections.get_connection(id) do
      nil ->
        socket
        |> put_flash(:error, gettext("Connection not found"))
        |> assign(:view_mode, :list)
        |> assign(:selected_connection, nil)
        |> assign_trail(:list)
        |> load_connections()

      connection ->
        setup_connection_view(socket, connection, mode)
    end
  end

  defp setup_connection_view(socket, connection, :edit) do
    changeset = Connection.settings_changeset(connection, %{})

    socket
    |> assign(:view_mode, :edit)
    |> assign(:selected_connection, connection)
    |> assign_form(changeset)
    |> assign_trail(:edit)
  end

  defp setup_connection_view(socket, connection, :show) do
    socket
    |> assign(:view_mode, :show)
    |> assign(:selected_connection, connection)
    |> assign_trail(:show)
  end

  defp handle_sync_action(socket, id) do
    case Connections.get_connection(id) do
      nil ->
        socket
        |> put_flash(:error, gettext("Connection not found"))
        |> assign(:view_mode, :list)
        |> assign(:selected_connection, nil)
        |> assign_trail(:list)
        |> load_connections()

      # A receiver connection pulls only once it is active here: a pending
      # one is a registration no admin of this site has approved, whatever
      # its sender says.
      %{direction: "receiver", status: status} when status != "active" ->
        socket
        |> put_flash(:error, gettext("This connection is not active, so it cannot sync"))
        |> assign(:view_mode, :list)
        |> assign(:selected_connection, nil)
        |> assign_trail(:list)
        |> load_connections()

      connection ->
        setup_sync_view(socket, connection)
    end
  end

  defp setup_sync_view(socket, connection) do
    send(self(), {:fetch_sender_tables, connection})

    socket
    |> assign(:view_mode, :sync)
    |> assign(:selected_connection, connection)
    |> assign_trail(:sync)
    |> assign(:sync_tables, [])
    |> assign(:sync_local_counts, %{})
    |> assign(:sync_local_checksums, %{})
    |> assign(:sync_loading, true)
    |> assign(:sync_error, nil)
    |> assign(:sync_rate_limited, nil)
    # The sender's download password, when it asks for one: typed on this
    # page, held here for as long as the page is open, sent with each
    # request to the sender and written nowhere.
    |> assign(:sync_password, nil)
    |> assign(:sync_password_needed, false)
    |> assign(:selected_sync_tables, MapSet.new())
    |> assign(:suggested_sync_tables, MapSet.new())
    |> assign(:sync_in_progress, false)
    |> assign(:sync_progress, nil)
    |> assign(:conflict_strategy, connection.default_conflict_strategy || "skip")
    |> assign(:sync_active_tab, :bulk)
    |> assign(:selected_detail_table, nil)
    |> assign(:detail_table_schema, nil)
    |> assign(:detail_filter, %{mode: :all, ids: "", range_start: "", range_end: ""})
    |> assign(:detail_preview, nil)
    |> assign(:loading_schema, false)
    |> assign(:loading_preview, false)
    |> assign(:local_table_exists, true)
    |> assign(:creating_table, false)
  end

  defp load_connections(socket, opts \\ []) do
    direction = socket.assigns[:direction_filter]
    filter_opts = if direction, do: [direction: direction], else: []

    sender_connections =
      Connections.list_connections(Keyword.put(filter_opts, :direction, "sender"))

    receiver_connections =
      Connections.list_connections(Keyword.put(filter_opts, :direction, "receiver"))

    # Only do async HTTP calls on initial load, not on PubSub updates
    # This prevents feedback loops where status queries trigger broadcasts
    unless Keyword.get(opts, :skip_async, false) do
      # Fetch sender statuses for receiver connections (async)
      fetch_sender_statuses(receiver_connections)

      # Verify receiver connections still exist for sender connections (async)
      # This handles cases where receiver severed but notification was missed
      verify_receiver_connections(sender_connections)
    end

    socket
    |> assign(:sender_connections, sender_connections)
    |> assign(:receiver_connections, receiver_connections)
  end

  # Status fetch + verification helpers live in ConnectionsLive.Status to
  # keep this file focused on the LV callbacks themselves. The sibling
  # module spawns linked tasks that post result messages back to this LV.
  defdelegate fetch_sender_statuses(receiver_connections),
    to: PhoenixKitSync.Web.ConnectionsLive.Status

  defdelegate verify_receiver_connections(sender_connections),
    to: PhoenixKitSync.Web.ConnectionsLive.Status

  @impl true
  def handle_event("filter", %{"direction" => direction}, socket) do
    params = if direction != "", do: %{direction: direction}, else: %{}
    path = path_with_params(socket, "/admin/sync/connections", params)
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("new_connection", _params, socket) do
    path = path_with_params(socket, "/admin/sync/connections", %{action: "new"})
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("show_connection", %{"uuid" => uuid}, socket) do
    path = path_with_params(socket, "/admin/sync/connections", %{action: "show", id: uuid})
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("edit_connection", %{"uuid" => uuid}, socket) do
    path = path_with_params(socket, "/admin/sync/connections", %{action: "edit", id: uuid})
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("cancel", _params, socket) do
    path = Routes.path("/admin/sync/connections", locale: socket.assigns.current_locale)
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("validate", %{"connection" => params}, socket) do
    changeset =
      case socket.assigns.view_mode do
        :new ->
          %Connection{}
          |> Connection.changeset(params)
          |> Map.put(:action, :validate)

        :edit ->
          socket.assigns.selected_connection
          |> Connection.settings_changeset(params)
          |> Map.put(:action, :validate)
      end

    {:noreply, assign_form(socket, changeset)}
  end

  def handle_event("save", %{"connection" => params}, socket) do
    case socket.assigns.view_mode do
      :new -> do_create_connection(socket, params)
      :edit -> do_update_connection(socket, params)
    end
  end

  def handle_event("approve_connection", %{"uuid" => uuid}, socket) do
    connection = Connections.get_connection!(uuid)
    actor_uuid = Actor.uuid(socket)

    case Connections.approve_connection(connection, actor_uuid: actor_uuid) do
      {:ok, updated_connection} ->
        # Fire-and-forget: the DB change is committed; the remote site must
        # hear about it even if the admin closes the tab.
        notify_remote_async(fn ->
          ConnectionNotifier.notify_status_change(updated_connection, "active")
        end)

        socket =
          socket
          |> put_flash(:info, gettext("Connection approved"))
          |> load_connections()

        {:noreply, socket}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to approve connection"))}
    end
  end

  def handle_event("suspend_connection", %{"uuid" => uuid}, socket) do
    connection = Connections.get_connection!(uuid)
    actor_uuid = Actor.uuid(socket)

    case Connections.suspend_connection(connection, actor_uuid: actor_uuid) do
      {:ok, updated_connection} ->
        notify_remote_async(fn ->
          ConnectionNotifier.notify_status_change(updated_connection, "suspended")
        end)

        socket =
          socket
          |> put_flash(:info, gettext("Connection suspended"))
          |> load_connections()

        {:noreply, socket}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to suspend connection"))}
    end
  end

  def handle_event("reactivate_connection", %{"uuid" => uuid}, socket) do
    connection = Connections.get_connection!(uuid)
    actor_uuid = Actor.uuid(socket)

    case Connections.reactivate_connection(connection, actor_uuid: actor_uuid) do
      {:ok, updated_connection} ->
        notify_remote_async(fn ->
          ConnectionNotifier.notify_status_change(updated_connection, "active")
        end)

        socket =
          socket
          |> put_flash(:info, gettext("Connection reactivated"))
          |> load_connections()

        {:noreply, socket}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to reactivate connection"))}
    end
  end

  def handle_event("revoke_connection", %{"uuid" => uuid}, socket) do
    connection = Connections.get_connection!(uuid)
    actor_uuid = Actor.uuid(socket)

    case Connections.revoke_connection(connection,
           actor_uuid: actor_uuid,
           reason: gettext("Revoked by admin")
         ) do
      {:ok, updated_connection} ->
        notify_remote_async(fn ->
          ConnectionNotifier.notify_status_change(updated_connection, "revoked")
        end)

        socket =
          socket
          |> put_flash(:info, gettext("Connection revoked"))
          |> load_connections()

        {:noreply, socket}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to revoke connection"))}
    end
  end

  # Older tabs may still send the event. Rotation cannot update the peer
  # with the current protocol; discarding its new token severs the link.
  def handle_event("regenerate_token", _params, socket) do
    {:noreply,
     put_flash(
       socket,
       :error,
       gettext("To replace a connection token, delete the connection and create it again")
     )}
  end

  def handle_event("delete_connection", %{"uuid" => uuid}, socket) do
    connection = Connections.get_connection!(uuid)
    actor_uuid = Actor.uuid(socket)

    case Connections.delete_connection(connection, actor_uuid: actor_uuid) do
      {:ok, _connection} ->
        notify_remote_async(fn -> ConnectionNotifier.notify_delete(connection) end)

        message =
          if connection.direction == "receiver",
            do: gettext("Connection severed"),
            else: gettext("Connection deleted")

        socket =
          socket
          |> put_flash(:info, message)
          |> load_connections()

        path = Routes.path("/admin/sync/connections", locale: socket.assigns.current_locale)
        {:noreply, push_patch(socket, to: path)}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to delete connection"))}
    end
  end

  def handle_event("start_sync", %{"uuid" => uuid}, socket) do
    path = path_with_params(socket, "/admin/sync/connections", %{action: "sync", id: uuid})
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("refresh_tables", _params, socket) do
    connection = socket.assigns.selected_connection
    socket = assign(socket, :sync_loading, true)
    send(self(), {:fetch_sender_tables, connection})
    {:noreply, socket}
  end

  # The field is named "password" so the endpoint's parameter filter keeps
  # it out of the event log.
  def handle_event("set_sync_password", %{"password" => password}, socket)
      when is_binary(password) and password != "" do
    socket =
      socket
      |> assign(:sync_password, password)
      |> assign(:sync_password_needed, false)
      |> assign(:sync_error, nil)
      |> assign(:sync_loading, true)

    send(self(), {:fetch_sender_tables, socket.assigns.selected_connection})
    {:noreply, socket}
  end

  def handle_event("set_sync_password", _params, socket), do: {:noreply, socket}

  def handle_event("toggle_table", %{"table" => table_name}, socket) do
    selected = socket.assigns.selected_sync_tables
    tables = socket.assigns.sync_tables

    selected =
      if MapSet.member?(selected, table_name) do
        MapSet.delete(selected, table_name)
      else
        # Auto-include FK dependencies (recursively)
        deps = get_table_dependencies(table_name, tables)

        Enum.reduce([table_name | deps], selected, fn t, acc ->
          MapSet.put(acc, t)
        end)
      end

    suggested = compute_suggested_tables(selected, tables)

    socket =
      socket
      |> assign(:selected_sync_tables, selected)
      |> assign(:suggested_sync_tables, suggested)

    {:noreply, socket}
  end

  def handle_event("toggle_all_tables", _params, socket) do
    tables = socket.assigns.sync_tables
    selected = socket.assigns.selected_sync_tables
    all_names = Enum.map(tables, fn t -> t.name || t["name"] end) |> MapSet.new()

    selected =
      if MapSet.equal?(selected, all_names) do
        MapSet.new()
      else
        all_names
      end

    suggested = compute_suggested_tables(selected, tables)

    socket =
      socket
      |> assign(:selected_sync_tables, selected)
      |> assign(:suggested_sync_tables, suggested)

    {:noreply, socket}
  end

  def handle_event("select_all_tables", _params, socket) do
    tables = socket.assigns.sync_tables
    all_names = Enum.map(tables, fn t -> t.name || t["name"] end) |> MapSet.new()

    socket =
      socket
      |> assign(:selected_sync_tables, all_names)
      |> assign(:suggested_sync_tables, MapSet.new())

    {:noreply, socket}
  end

  def handle_event("deselect_all_tables", _params, socket) do
    socket =
      socket
      |> assign(:selected_sync_tables, MapSet.new())
      |> assign(:suggested_sync_tables, MapSet.new())

    {:noreply, socket}
  end

  def handle_event("select_different_tables", _params, socket) do
    tables = socket.assigns.sync_tables
    local_counts = socket.assigns.sync_local_counts
    local_checksums = socket.assigns.sync_local_checksums

    different_tables =
      tables
      |> Enum.filter(fn table ->
        table_differs?(table, local_counts, local_checksums)
      end)
      |> Enum.map(&get_table_field(&1, :name))

    selected = MapSet.new(different_tables)
    suggested = compute_suggested_tables(selected, tables)

    socket =
      socket
      |> assign(:selected_sync_tables, selected)
      |> assign(:suggested_sync_tables, suggested)

    {:noreply, socket}
  end

  def handle_event("change_conflict_strategy", %{"strategy" => strategy}, socket) do
    {:noreply, assign(socket, :conflict_strategy, strategy)}
  end

  def handle_event("execute_sync", _params, socket) do
    tables = socket.assigns.sync_tables

    selected_tables =
      socket.assigns.selected_sync_tables
      |> MapSet.to_list()
      |> sort_by_dependencies(tables)

    if Enum.empty?(selected_tables) do
      {:noreply, put_flash(socket, :error, gettext("Please select at least one table"))}
    else
      socket =
        socket
        |> assign(:sync_in_progress, true)
        |> assign(:sync_progress, %{
          run_ref: make_ref(),
          total: length(selected_tables),
          current: 0,
          tables_done: 0,
          records_fetched: 0,
          records_skipped: 0,
          records_errors: 0,
          table_results: [],
          current_pass_results: [],
          retry_pass: 0,
          uuid_remap: %{},
          table: nil,
          status: :running
        })

      # Start the sync process
      send(self(), {:do_pull_table, socket.assigns.sync_progress.run_ref, selected_tables, 0})

      {:noreply, socket}
    end
  end

  # Precise Transfer Tab Events
  def handle_event("switch_sync_tab", %{"tab" => "bulk"}, socket) do
    {:noreply, assign(socket, :sync_active_tab, :bulk)}
  end

  def handle_event("switch_sync_tab", %{"tab" => "details"}, socket) do
    {:noreply, assign(socket, :sync_active_tab, :details)}
  end

  def handle_event("select_detail_table", %{"table" => ""}, socket) do
    socket =
      socket
      |> assign(:selected_detail_table, nil)
      |> assign(:detail_table_schema, nil)
      |> assign(:detail_preview, nil)
      |> assign(:detail_filter, %{mode: :all, ids: "", range_start: "", range_end: ""})

    {:noreply, socket}
  end

  def handle_event("select_detail_table", %{"table" => table_name}, socket) do
    connection = socket.assigns.selected_connection

    socket =
      socket
      |> assign(:selected_detail_table, table_name)
      |> assign(:loading_schema, true)
      |> assign(:detail_table_schema, nil)
      |> assign(:detail_preview, nil)
      |> assign(:detail_filter, %{mode: :all, ids: "", range_start: "", range_end: ""})

    # Fetch schema for the selected table
    send(self(), {:fetch_table_schema, connection, table_name})

    {:noreply, socket}
  end

  def handle_event("update_detail_filter", params, socket) do
    mode =
      case params["mode"] do
        "all" -> :all
        "ids" -> :ids
        "range" -> :range
        _ -> socket.assigns.detail_filter.mode
      end

    filter = %{
      mode: mode,
      ids: params["ids"] || socket.assigns.detail_filter.ids,
      range_start: params["range_start"] || socket.assigns.detail_filter.range_start,
      range_end: params["range_end"] || socket.assigns.detail_filter.range_end
    }

    {:noreply, assign(socket, :detail_filter, filter)}
  end

  def handle_event("preview_detail_records", _params, socket) do
    table = socket.assigns.selected_detail_table
    connection = socket.assigns.selected_connection

    if table do
      socket = assign(socket, :loading_preview, true)
      send(self(), {:fetch_preview_records, connection, table, socket.assigns.detail_filter})
      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  def handle_event("create_detail_table", _params, socket) do
    table = socket.assigns.selected_detail_table
    schema = socket.assigns.detail_table_schema

    if table && schema do
      socket = assign(socket, :creating_table, true)

      # Create the table locally based on schema. A sender from before
      # table-schema carried primary_key reports none: a table created from
      # that would have no key, and every pull of it is refused, so it is
      # not created at all.
      case create_table_with_key(table, schema, Actor.uuid(socket)) do
        :ok ->
          socket =
            socket
            |> assign(:creating_table, false)
            |> assign(:local_table_exists, true)
            |> put_flash(:info, gettext("Table %{table} created successfully", table: table))

          {:noreply, socket}

        {:error, reason} ->
          Logger.error(
            "[ConnectionsLive] Create table #{inspect(table)} failed | reason=#{inspect(reason)}"
          )

          socket =
            socket
            |> assign(:creating_table, false)
            |> put_flash(
              :error,
              gettext("Failed to create table: %{reason}", reason: Errors.message(reason))
            )

          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("transfer_detail_table", _params, socket) do
    table = socket.assigns.selected_detail_table
    connection = socket.assigns.selected_connection
    filter = socket.assigns.detail_filter

    if table do
      socket =
        socket
        |> assign(:sync_in_progress, true)
        |> assign(:sync_progress, %{
          run_ref: make_ref(),
          total: 1,
          current: 1,
          tables_done: 0,
          records_fetched: 0,
          records_skipped: 0,
          records_errors: 0,
          table_results: [],
          table: table,
          status: :running
        })

      # Start the transfer
      send(
        self(),
        {:start_detail_sync, socket.assigns.sync_progress.run_ref, connection, table, filter}
      )

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  # ===========================================
  # HANDLE_INFO CALLBACKS FOR SYNC
  # ===========================================

  @impl true
  def handle_info({:fetch_sender_tables, connection}, socket) do
    liveview_pid = self()

    # Linked: result is only used to render the table picker; no point
    # continuing if the LV is gone.
    password = socket.assigns.sync_password

    Task.start_link(fn ->
      result =
        ConnectionNotifier.fetch_sender_tables(connection,
          password: password,
          on_rate_limited: rate_limit_notifier(liveview_pid)
        )

      send(liveview_pid, {:sender_tables_result, result})
    end)

    {:noreply, socket}
  end

  @impl true
  def handle_info({:sender_tables_result, result}, socket) do
    socket =
      case result do
        {:ok, tables} ->
          # Get local counts and checksums for comparison
          {local_counts, local_checksums} = build_local_counts_and_checksums(tables)

          socket
          |> assign(:sync_tables, tables)
          |> assign(:sync_local_counts, local_counts)
          |> assign(:sync_local_checksums, local_checksums)
          |> assign(:sync_loading, false)
          |> assign(:sync_error, nil)

        {:error, :offline} ->
          socket
          |> assign(:sync_loading, false)
          |> assign(:sync_error, gettext("Sender site is offline or unreachable"))

        # No password yet: ask for it. One was sent: it was wrong, say so
        # and ask again.
        {:error, :invalid_password} ->
          message =
            if socket.assigns.sync_password,
              do: Errors.message(:invalid_password),
              else: gettext("This connection asks for its download password")

          socket
          |> assign(:sync_loading, false)
          |> assign(:sync_error, message)
          |> ask_sync_password()

        {:error, reason} ->
          socket
          |> assign(:sync_loading, false)
          |> assign(
            :sync_error,
            gettext("Failed to fetch tables: %{reason}", reason: Errors.message(reason))
          )
      end

    {:noreply, socket}
  end

  @impl true
  def handle_info({:fetch_table_schema, connection, table_name}, socket) do
    liveview_pid = self()

    # Linked: schema fetch is render-only.
    password = socket.assigns.sync_password

    Task.start_link(fn ->
      result =
        ConnectionNotifier.fetch_table_schema(connection, table_name,
          password: password,
          on_rate_limited: rate_limit_notifier(liveview_pid)
        )

      send(liveview_pid, {:table_schema_result, table_name, result})
    end)

    {:noreply, socket}
  end

  @impl true
  def handle_info({:table_schema_result, table_name, result}, socket) do
    # Only update if still on the same table
    if socket.assigns.selected_detail_table == table_name do
      socket =
        case result do
          {:ok, schema} ->
            local_exists = SchemaInspector.table_exists?(table_name)

            socket
            |> assign(:detail_table_schema, schema)
            |> assign(:loading_schema, false)
            |> assign(:local_table_exists, local_exists)

          {:error, reason} ->
            socket
            |> assign(:detail_table_schema, nil)
            |> assign(:loading_schema, false)
            |> ask_sync_password(reason)
            |> put_flash(
              :error,
              gettext("Failed to load schema: %{reason}", reason: Errors.message(reason))
            )
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:fetch_preview_records, connection, table_name, filter}, socket) do
    liveview_pid = self()

    # Linked: record preview is render-only.
    password = socket.assigns.sync_password

    Task.start_link(fn ->
      opts =
        case filter.mode do
          :all ->
            [limit: 10]

          :ids ->
            [ids: parse_id_list(filter.ids), limit: 10]

          :range ->
            [id_range: {parse_int(filter.range_start), parse_int(filter.range_end)}, limit: 10]
        end

      opts =
        Keyword.merge(opts,
          password: password,
          on_rate_limited: rate_limit_notifier(liveview_pid)
        )

      result = ConnectionNotifier.fetch_table_records(connection, table_name, opts)
      send(liveview_pid, {:preview_records_result, table_name, result})
    end)

    {:noreply, socket}
  end

  @impl true
  def handle_info({:preview_records_result, table_name, result}, socket) do
    if socket.assigns.selected_detail_table == table_name do
      socket =
        case result do
          {:ok, records} ->
            socket
            |> assign(:detail_preview, %{records: Enum.take(records, 10), total: length(records)})
            |> assign(:loading_preview, false)

          {:error, reason} ->
            socket
            |> assign(:detail_preview, nil)
            |> assign(:loading_preview, false)
            |> ask_sync_password(reason)
            |> put_flash(
              :error,
              gettext("Failed to load preview: %{reason}", reason: Errors.message(reason))
            )
        end

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  # Imports finish even when this page closes. Queued work and replies
  # belong to their original run, never a newly opened connection's sync.
  def handle_info({:start_detail_sync, run_ref, connection, table, filter}, socket) do
    if current_run?(socket, run_ref),
      do: handle_info({:start_detail_sync, connection, table, filter}, socket),
      else: {:noreply, socket}
  end

  def handle_info({:do_pull_table, run_ref, tables, index}, socket) do
    if current_run?(socket, run_ref),
      do: handle_info({:do_pull_table, tables, index}, socket),
      else: {:noreply, socket}
  end

  def handle_info({:sync_table_complete, run_ref, table, result, rest, index, remap}, socket) do
    if current_run?(socket, run_ref),
      do: handle_info({:sync_table_complete, table, result, rest, index, remap}, socket),
      else: {:noreply, socket}
  end

  def handle_info({:sync_table_complete, run_ref, table, result}, socket) do
    if current_run?(socket, run_ref),
      do: handle_info({:sync_table_complete, table, result}, socket),
      else: {:noreply, socket}
  end

  @impl true
  def handle_info({:start_detail_sync, connection, table, filter}, socket) do
    liveview_pid = self()
    run_ref = socket.assigns.sync_progress.run_ref
    strategy = socket.assigns.conflict_strategy
    actor_uuid = Actor.uuid(socket)
    password = socket.assigns.sync_password

    # Supervised: this actually mutates the local DB mid-stream; cancelling
    # mid-flight would leave partial imports. Let it run to completion and
    # report its result even if the admin navigated away.
    notify_remote_async(fn ->
      result =
        guard_pull(table, {:error, :pull_failed}, fn ->
          filter_opts =
            case filter.mode do
              :all ->
                []

              :ids ->
                [ids: parse_id_list(filter.ids)]

              :range ->
                [id_range: {parse_int(filter.range_start), parse_int(filter.range_end)}]
            end

          opts =
            [
              conflict_strategy: strategy,
              actor_uuid: actor_uuid,
              password: password,
              on_rate_limited: rate_limit_notifier(liveview_pid)
            ] ++ filter_opts

          ConnectionNotifier.pull_table_data(connection, table, opts)
        end)

      send(liveview_pid, {:sync_table_complete, run_ref, table, result})
    end)

    {:noreply, socket}
  end

  @impl true
  def handle_info({:do_pull_table, [], _index}, socket) do
    progress = socket.assigns.sync_progress
    table_results = Map.get(progress, :table_results, [])
    retry_pass = Map.get(progress, :retry_pass, 0)
    max_retries = 3

    # Find tables that had errors. A table the sender cut short is not one
    # of them: another pass pulls the same rows and is cut at the same row.
    failed_tables =
      for tr <- table_results, tr.errors > 0, not Map.get(tr, :truncated, false), do: tr.table

    if failed_tables != [] && retry_pass < max_retries do
      # Check if last pass made any progress (imported anything)
      pass_results = Map.get(progress, :current_pass_results, [])

      made_progress =
        retry_pass == 0 ||
          Enum.any?(pass_results, fn tr -> tr.imported > 0 end)

      if made_progress do
        # Retry failed tables
        progress =
          progress
          |> Map.put(:retry_pass, retry_pass + 1)
          |> Map.put(:current_pass_results, [])
          |> Map.put(:current, 0)
          |> Map.put(:total, length(failed_tables))
          |> Map.put(:table, nil)
          |> Map.put(:status, :retrying)

        socket = assign(socket, :sync_progress, progress)
        send(self(), {:do_pull_table, progress.run_ref, failed_tables, 0})
        {:noreply, socket}
      else
        # No progress on last retry — stop
        progress = Map.put(progress, :status, :completed)

        socket =
          socket
          |> assign(:sync_in_progress, false)
          |> assign(:sync_progress, progress)

        {:noreply, socket}
      end
    else
      # No errors or max retries reached
      progress = Map.put(progress, :status, :completed)

      socket =
        socket
        |> assign(:sync_in_progress, false)
        |> assign(:sync_progress, progress)

      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:do_pull_table, [table | rest], index}, socket) do
    liveview_pid = self()
    run_ref = socket.assigns.sync_progress.run_ref
    connection = socket.assigns.selected_connection
    strategy = socket.assigns.conflict_strategy
    actor_uuid = Actor.uuid(socket)
    uuid_remap = Map.get(socket.assigns.sync_progress, :uuid_remap, %{})
    password = socket.assigns.sync_password

    progress =
      socket.assigns.sync_progress
      |> Map.put(:current, index + 1)
      |> Map.put(:table, table)

    socket = assign(socket, :sync_progress, progress)

    # Supervised: same reason as detail sync above — importer writes to the
    # local DB and must finish even if the LV dies.
    notify_remote_async(fn ->
      pull = fn ->
        ConnectionNotifier.pull_table_data_with_remap(
          connection,
          table,
          uuid_remap,
          conflict_strategy: strategy,
          actor_uuid: actor_uuid,
          password: password,
          on_rate_limited: rate_limit_notifier(liveview_pid)
        )
      end

      case guard_pull(table, {:error, :pull_failed, uuid_remap}, pull) do
        {:ok, import_result, updated_remap} ->
          send(
            liveview_pid,
            {:sync_table_complete, run_ref, table, {:ok, import_result}, rest, index + 1,
             updated_remap}
          )

        {:error, reason, unchanged_remap} ->
          send(
            liveview_pid,
            {:sync_table_complete, run_ref, table, {:error, reason}, rest, index + 1,
             unchanged_remap}
          )
      end
    end)

    {:noreply, socket}
  end

  @impl true
  def handle_info({:sync_table_complete, table, result, rest, index, updated_remap}, socket) do
    progress = Map.put(socket.assigns.sync_progress, :uuid_remap, updated_remap)
    socket = assign(socket, :sync_progress, progress)
    socket = process_table_sync_result(socket, table, result)
    send(self(), {:do_pull_table, socket.assigns.sync_progress.run_ref, rest, index})
    {:noreply, socket}
  end

  @impl true
  def handle_info({:sync_table_complete, table, result, rest, index}, socket) do
    socket = process_table_sync_result(socket, table, result)
    send(self(), {:do_pull_table, socket.assigns.sync_progress.run_ref, rest, index})
    {:noreply, socket}
  end

  @impl true
  def handle_info({:sync_table_complete, table, result}, socket) do
    # Single table sync (from precise transfer)
    socket = process_table_sync_result(socket, table, result)
    progress = Map.put(socket.assigns.sync_progress, :status, :completed)

    socket =
      socket
      |> assign(:sync_in_progress, false)
      |> assign(:sync_progress, progress)

    {:noreply, socket}
  end

  # The sender answered 429 and the request waits `seconds` before it is
  # sent again. The notice stays for that long, unless a later wait
  # replaces it.
  def handle_info({:sync_rate_limited, seconds}, socket) when is_integer(seconds) do
    ref = make_ref()
    Process.send_after(self(), {:sync_rate_limit_over, ref}, seconds * 1000)
    {:noreply, assign(socket, :sync_rate_limited, %{seconds: seconds, ref: ref})}
  end

  def handle_info({:sync_rate_limit_over, ref}, socket) do
    case socket.assigns[:sync_rate_limited] do
      %{ref: ^ref} -> {:noreply, assign(socket, :sync_rate_limited, nil)}
      _other -> {:noreply, socket}
    end
  end

  def handle_info({:sender_status_fetched, connection_uuid, status}, socket) do
    sender_statuses = Map.put(socket.assigns.sender_statuses, connection_uuid, status)

    # Reload connections from DB: a status change made on another node
    # does not reach this LiveView through PubSub. Asking the sender for its
    # status changes nothing there (get-connection-status is a read).
    sender_connections =
      Connections.list_connections(direction: "sender")

    receiver_connections =
      Connections.list_connections(direction: "receiver")

    socket =
      socket
      |> assign(:sender_statuses, sender_statuses)
      |> assign(:sender_connections, sender_connections)
      |> assign(:receiver_connections, receiver_connections)

    {:noreply, socket}
  end

  def handle_info({:receiver_connection_severed, connection_uuid}, socket) do
    # Receiver reports connection not found on their side.
    # Instead of auto-deleting (which can cascade on shared-DB setups or
    # during hot reloads), suspend the connection so the admin can investigate.
    case Connections.get_connection(connection_uuid) do
      nil ->
        {:noreply, socket}

      %{status: "suspended"} ->
        # Already suspended, don't re-suspend
        {:noreply, socket}

      connection ->
        Logger.warning(
          "[Sync.Connections] Remote site reports connection not found, suspending " <>
            "| uuid=#{connection.uuid} " <>
            "| name=#{inspect(connection.name)} " <>
            "| site_url=#{connection.site_url}"
        )

        case Connections.update_connection(connection, %{
               status: "suspended",
               suspended_at: DateTime.utc_now() |> DateTime.truncate(:second),
               suspended_reason: "Remote site reports connection not found"
             }) do
          {:ok, _} ->
            socket =
              socket
              |> put_flash(
                :warning,
                gettext(
                  "Connection '%{name}' suspended — remote site reports it no longer exists. You can delete it or reactivate and re-verify.",
                  name: connection.name
                )
              )
              |> load_connections()

            {:noreply, socket}

          {:error, _} ->
            {:noreply, socket}
        end
    end
  end

  # PubSub handlers for real-time updates
  # Most use skip_async: true to prevent feedback loops.
  # connection_created needs async to fetch sender status for new receivers.
  def handle_info({:connection_created, _connection_uuid}, socket) do
    {:noreply, load_connections(socket)}
  end

  def handle_info({:connection_status_changed, _connection_uuid, _status}, socket) do
    {:noreply, load_connections(socket, skip_async: true)}
  end

  def handle_info({:connection_deleted, _connection_uuid}, socket) do
    {:noreply, load_connections(socket, skip_async: true)}
  end

  def handle_info({:connection_updated, _connection_uuid}, socket) do
    {:noreply, load_connections(socket, skip_async: true)}
  end

  # Catch-all so a stray PubSub message or an internal monitor signal can't
  # crash the LV (which would lose any unsaved form input the admin has
  # typed). Receiver, Sender, History, and Index LVs share this clause.
  def handle_info(msg, socket) do
    Logger.debug("[ConnectionsLive] unhandled message | msg=#{inspect(msg)}")
    {:noreply, socket}
  end

  defp create_table_with_key(table, schema, actor_uuid) do
    case SchemaInspector.normalize_schema_def(schema) do
      %{"primary_key" => []} -> {:error, :schema_without_primary_key}
      _with_key -> SchemaInspector.create_table(table, schema, actor_uuid: actor_uuid)
    end
  end

  # What a request to the sender calls before it waits out a 429.
  defp rate_limit_notifier(liveview_pid),
    do: fn seconds -> send(liveview_pid, {:sync_rate_limited, seconds}) end

  # Runs one table's pull inside its supervised task. Whatever the pull
  # does — return, raise or exit — the task ends with a result to send,
  # so the LiveView always hears back and `sync_in_progress` clears. A
  # crash gives `failed`: the log gets the details, the page only the
  # error atom (an exception message can quote row values).
  defp guard_pull(table, failed, fun) do
    fun.()
  catch
    kind, reason ->
      Logger.error(
        "[ConnectionsLive] Pull of #{table} crashed - " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      failed
  end

  @doc false
  # Public-but-not-API: exposed so tests can pin the gettext-translated
  # error strings without driving a full sync flow. Used internally by
  # process_table_sync_result/3.
  def extract_sync_counts(result) do
    case result do
      {:ok, %{imported: imported, skipped: skipped, errors: errors} = import_result} ->
        {imported, skipped, errors, import_result_message(import_result)}

      {:ok, %{imported: count}} ->
        {count, 0, 0, nil}

      {:error, reason} ->
        {0, 0, 0, sync_error_message(reason)}

      _ ->
        {0, 0, 0, gettext("Unknown error")}
    end
  end

  # What an imported table still has to say: the sender cut it (the rows
  # that came are in), records carried columns this table lacks, or both.
  defp import_result_message(import_result) do
    truncated =
      case import_result do
        %{truncated: true, unsupported_key_type: type} when is_binary(type) ->
          Errors.message({:truncated_key_type, type})

        %{truncated: true} ->
          sync_error_message(:truncated)

        _whole ->
          nil
      end

    unknown_columns =
      case Map.get(import_result, :unknown_columns) do
        [_ | _] = columns ->
          gettext("Columns not in the local table: %{columns}", columns: Enum.join(columns, ", "))

        _none ->
          nil
      end

    case Enum.reject([truncated, unknown_columns], &is_nil/1) do
      [] -> nil
      messages -> Enum.join(messages, ". ")
    end
  end

  defp sync_error_message(:offline), do: gettext("Sender is offline")
  defp sync_error_message(:unauthorized), do: gettext("Unauthorized - check connection token")
  defp sync_error_message(:table_not_found), do: gettext("Table not found on sender")

  # `Errors.message/1` answers an atom it does not know with `inspect/1`.
  defp sync_error_message(reason) when is_atom(reason) do
    text = Errors.message(reason)
    if text == inspect(reason), do: unworded_failure(reason), else: text
  end

  defp sync_error_message(reason) when is_binary(reason), do: reason

  defp sync_error_message(reason), do: unworded_failure(reason)

  defp unworded_failure(reason) do
    Logger.error("[ConnectionsLive] Table sync failed | reason=#{reason_shape(reason)}")
    gettext("Sync failed. See the server log for details.")
  end

  # Only the shape: a term nobody named may carry a token or a URL.
  defp reason_shape(reason) when is_atom(reason), do: inspect(reason)

  defp reason_shape(reason) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: "{#{inspect(elem(reason, 0))}, …}"

  defp reason_shape(_reason), do: "(withheld)"

  # A table that failed as a whole (offline sender, import that raised, no
  # primary key) has no per-record errors to count, only an error_message.
  # The run still finished, but not cleanly.
  defp sync_has_errors?(progress) do
    Map.get(progress, :records_errors, 0) > 0 or
      Enum.any?(Map.get(progress, :table_results, []), &table_failed?/1)
  end

  defp table_failed?(table_result), do: is_binary(Map.get(table_result, :error_message))

  attr :table_result, :map, required: true

  defp table_error_line(assigns) do
    ~H"""
    <div
      :if={table_failed?(@table_result)}
      class="font-sans text-error whitespace-normal"
      data-table-error={@table_result.table}
    >
      {@table_result.error_message}
    </div>
    """
  end

  # The sender refused the download password (none was sent, or a wrong
  # one): the one held is dropped and the page asks for it.
  defp ask_sync_password(socket, reason \\ :invalid_password)

  defp ask_sync_password(socket, :invalid_password) do
    socket
    |> assign(:sync_password, nil)
    |> assign(:sync_password_needed, true)
  end

  defp ask_sync_password(socket, _other_reason), do: socket

  defp current_run?(socket, run_ref) do
    case socket.assigns[:sync_progress] do
      %{run_ref: ^run_ref} -> true
      _ -> false
    end
  end

  # Extract counts, merge retries, and update this run's progress.
  defp process_table_sync_result(socket, table, result) do
    socket =
      case result do
        {:error, reason} -> ask_sync_password(socket, reason)
        _other -> socket
      end

    {records_fetched, records_skipped, records_errors, error_message} =
      extract_sync_counts(result)

    table_result = %{
      table: table,
      imported: records_fetched,
      skipped: records_skipped,
      errors: records_errors,
      error_message: error_message,
      truncated: match?({:ok, %{truncated: true}}, result)
    }

    progress = socket.assigns.sync_progress
    retry_pass = Map.get(progress, :retry_pass, 0)
    existing_results = Map.get(progress, :table_results, [])

    table_results =
      if retry_pass > 0 do
        # Find previous result for this table and merge counts
        case Enum.split_with(existing_results, &(&1.table == table)) do
          {[prev], other_results} ->
            merged = %{
              table: table,
              imported: prev.imported + records_fetched,
              skipped: prev.skipped + records_skipped,
              errors: records_errors,
              error_message: error_message,
              truncated: table_result.truncated,
              retried: true
            }

            other_results ++ [merged]

          _ ->
            existing_results ++ [table_result]
        end
      else
        existing_results ++ [table_result]
      end

    # Recalculate totals from table_results
    totals =
      Enum.reduce(table_results, %{fetched: 0, skipped: 0, errors: 0}, fn tr, acc ->
        %{
          fetched: acc.fetched + tr.imported,
          skipped: acc.skipped + tr.skipped,
          errors: acc.errors + tr.errors
        }
      end)

    # tables_done reflects unique tables completed, not current pass count
    unique_tables_done =
      table_results
      |> Enum.map(& &1.table)
      |> Enum.uniq()
      |> length()

    progress =
      progress
      |> Map.put(:tables_done, unique_tables_done)
      |> Map.put(:records_fetched, totals.fetched)
      |> Map.put(:records_skipped, totals.skipped)
      |> Map.put(:records_errors, totals.errors)
      |> Map.put(:table_results, table_results)
      |> Map.update(:current_pass_results, [table_result], &(&1 ++ [table_result]))

    assign(socket, :sync_progress, progress)
  end

  # Get all FK dependencies for a table (recursive)
  defp get_table_dependencies(table_name, tables) do
    get_table_dependencies(table_name, tables, MapSet.new())
    |> MapSet.to_list()
  end

  # Compute tables that depend on any selected table but aren't selected themselves.
  # These are "suggested" — they reference selected tables via FK and may be needed
  # for the imported data to function correctly (e.g., roles when importing users).
  defp compute_suggested_tables(selected, tables) do
    if MapSet.size(selected) == 0 do
      MapSet.new()
    else
      tables
      |> Enum.filter(fn table ->
        name = get_table_field(table, :name)
        deps = get_table_field(table, :depends_on) || []

        # Not already selected, but depends on at least one selected table
        not MapSet.member?(selected, name) and
          Enum.any?(deps, &MapSet.member?(selected, &1))
      end)
      |> Enum.map(&get_table_field(&1, :name))
      |> MapSet.new()
    end
  end

  defp get_table_dependencies(table_name, tables, visited) do
    if MapSet.member?(visited, table_name) do
      visited
    else
      deps = get_direct_dependencies(table_name, tables)

      Enum.reduce(deps, visited, fn dep, acc ->
        acc
        |> MapSet.put(dep)
        |> then(&get_table_dependencies(dep, tables, &1))
      end)
    end
  end

  defp get_direct_dependencies(table_name, tables) do
    case Enum.find(tables, fn t -> get_table_field(t, :name) == table_name end) do
      nil -> []
      table -> get_table_field(table, :depends_on) || []
    end
  end

  @doc false
  # Public-but-not-API, like extract_sync_counts/1: sorts the selected
  # tables so dependencies come first (topological sort), each table once.
  def sort_by_dependencies(table_names, tables) do
    # Build a dependency graph for selected tables only
    selected_set = MapSet.new(table_names)

    graph =
      Enum.reduce(table_names, %{}, fn name, acc ->
        deps =
          get_direct_dependencies(name, tables)
          |> Enum.filter(&MapSet.member?(selected_set, &1))

        Map.put(acc, name, deps)
      end)

    topo_sort(graph)
  end

  defp topo_sort(graph) do
    topo_sort(graph, Map.keys(graph), [], MapSet.new())
  end

  defp topo_sort(_graph, [], sorted, _visited), do: sorted

  defp topo_sort(graph, [node | rest], sorted, visited) do
    if MapSet.member?(visited, node) do
      topo_sort(graph, rest, sorted, visited)
    else
      {sorted, visited} = visit_node(graph, node, sorted, visited, MapSet.new())
      topo_sort(graph, rest, sorted, visited)
    end
  end

  defp visit_node(graph, node, sorted, visited, path) do
    if MapSet.member?(visited, node) do
      {sorted, visited}
    else
      visit_unvisited_node(graph, node, sorted, visited, path)
    end
  end

  defp visit_unvisited_node(graph, node, sorted, visited, path) do
    deps = Map.get(graph, node, [])

    # A node already on the path is being visited further up (a self
    # reference or an FK cycle); that visit appends it once its own
    # dependencies are in, so appending here too would list it twice.
    if MapSet.member?(path, node) do
      {sorted, visited}
    else
      path = MapSet.put(path, node)

      {sorted, visited} =
        Enum.reduce(deps, {sorted, visited}, fn dep, {s, v} ->
          visit_node(graph, dep, s, v, path)
        end)

      {sorted ++ [node], MapSet.put(visited, node)}
    end
  end

  # ===========================================
  # PRIVATE HELPERS FOR SAVE
  # ===========================================

  # A status is never taken from the form: a new connection is pending,
  # and only the Approve button (or the other status buttons) changes it,
  # each with its own audit entry.
  defp do_create_connection(socket, params) do
    actor_uuid = Actor.uuid(socket)

    params =
      params
      |> Map.drop(["status", :status])
      |> Map.put("created_by_uuid", actor_uuid)

    direction = params["direction"] || params[:direction]
    site_url = params["site_url"] || params[:site_url]
    conn_name = params["name"] || params[:name]

    Logger.info(
      "[Sync.Connections] Creating connection " <>
        "| direction=#{direction} " <>
        "| name=#{inspect(conn_name)} " <>
        "| site_url=#{site_url} " <>
        "| created_by=#{actor_uuid}"
    )

    case Connections.create_connection(params) do
      {:ok, connection, token} ->
        Logger.info(
          "[Sync.Connections] Connection created " <>
            "| uuid=#{connection.uuid} " <>
            "| direction=#{connection.direction} " <>
            "| site_url=#{connection.site_url} " <>
            "| status=#{connection.status}"
        )

        # Notify the remote site to register this connection (async)
        maybe_notify_remote(connection, token)

        socket =
          socket
          |> put_flash(:info, created_message(connection))
          |> load_connections()

        path = Routes.path("/admin/sync/connections", locale: socket.assigns.current_locale)
        {:noreply, push_patch(socket, to: path)}

      {:error, changeset} ->
        Logger.error(
          "[Sync.Connections] Failed to create connection " <>
            "| direction=#{direction} " <>
            "| site_url=#{site_url} " <>
            "| errors=#{inspect(changeset.errors)}"
        )

        {:noreply, assign_form(socket, changeset)}
    end
  end

  defp created_message(%{status: "pending"}),
    do:
      gettext(
        "Connection created. It is pending: approve it in the list before the other site can use it"
      )

  defp created_message(_connection), do: gettext("Connection created successfully")

  defp do_update_connection(socket, params) do
    actor_uuid = Actor.uuid(socket)

    case Connections.update_connection(
           socket.assigns.selected_connection,
           Map.drop(params, ["status", :status]),
           actor_uuid: actor_uuid
         ) do
      {:ok, _connection} ->
        socket =
          socket
          |> put_flash(:info, gettext("Connection updated successfully"))
          |> load_connections()

        path = Routes.path("/admin/sync/connections", locale: socket.assigns.current_locale)
        {:noreply, push_patch(socket, to: path)}

      {:error, changeset} ->
        {:noreply, assign_form(socket, changeset)}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <div class="container flex flex-col mx-auto px-4 py-6">
        <%!-- Header Section --%>
        <header class="w-full relative mb-6">
          <.link
            navigate={Routes.path("/admin/sync", locale: @current_locale)}
            class="btn btn-ghost btn-sm -mb-12"
          >
            <.icon name="hero-arrow-left" class="w-4 h-4" />
          </.link>

          <div class="text-center">
            <h1 class="text-4xl font-bold text-base-content mb-3">{gettext("Connections")}</h1>
            <p class="text-lg text-base-content">
              {gettext("Manage permanent connections for data sync")}
            </p>
          </div>
        </header>

        <%= if not @config.enabled do %>
          <div class="alert alert-warning mb-6">
            <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
            <span>{gettext("DB Sync module is disabled.")}</span>
          </div>
        <% end %>

        <%= case @view_mode do %>
          <% :list -> %>
            <.connections_list
              sender_connections={@sender_connections}
              receiver_connections={@receiver_connections}
              direction_filter={@direction_filter}
              sender_statuses={@sender_statuses}
            />
          <% :new -> %>
            <.connection_form changeset={@changeset} form={@form} action={:new} />
          <% :edit -> %>
            <.connection_form
              changeset={@changeset}
              form={@form}
              action={:edit}
              connection={@selected_connection}
            />
          <% :show -> %>
            <.connection_details connection={@selected_connection} />
          <% :sync -> %>
            <.sync_view
              connection={@selected_connection}
              tables={@sync_tables}
              local_counts={@sync_local_counts}
              local_checksums={@sync_local_checksums}
              loading={@sync_loading}
              error={@sync_error}
              rate_limited={@sync_rate_limited}
              password_needed={@sync_password_needed}
              selected_tables={@selected_sync_tables}
              suggested_tables={@suggested_sync_tables}
              sync_in_progress={@sync_in_progress}
              progress={@sync_progress}
              conflict_strategy={@conflict_strategy}
              active_tab={@sync_active_tab}
              selected_detail_table={@selected_detail_table}
              detail_table_schema={@detail_table_schema}
              detail_filter={@detail_filter}
              detail_preview={@detail_preview}
              loading_schema={@loading_schema}
              loading_preview={@loading_preview}
              local_table_exists={@local_table_exists}
              creating_table={@creating_table}
            />
        <% end %>
      </div>
    </div>
    """
  end

  # ===========================================
  # LIST VIEW
  # ===========================================

  defp connections_list(assigns) do
    ~H"""
    <div class="space-y-6">
      <%!-- Actions Bar --%>
      <div class="flex justify-between items-center">
        <div class="flex gap-2">
          <label class="select select-sm">
            <select
              phx-change="filter"
              name="direction"
            >
              <option value="" selected={@direction_filter == nil}>
                {gettext("All Connections")}
              </option>
              <option value="sender" selected={@direction_filter == "sender"}>
                {gettext("Outgoing Only")}
              </option>
              <option value="receiver" selected={@direction_filter == "receiver"}>
                {gettext("Incoming Only")}
              </option>
            </select>
          </label>
        </div>
        <button type="button" phx-click="new_connection" class="btn btn-primary btn-sm">
          <.icon name="hero-plus" class="w-4 h-4" /> {gettext("New Connection")}
        </button>
      </div>

      <%!-- Outgoing Connections --%>
      <%= if @direction_filter != "receiver" do %>
        <div class="card bg-base-100 shadow">
          <div class="card-body">
            <h2 class="card-title">
              <.icon name="hero-arrow-up-tray" class="w-5 h-5" /> {gettext("Outgoing")}
              <span class="badge badge-ghost">{length(@sender_connections)}</span>
            </h2>
            <p class="text-sm text-base-content/70 mb-4">
              {gettext("Sites that can pull data from this site")}
            </p>

            <%= if Enum.empty?(@sender_connections) do %>
              <p class="text-center text-base-content/50 py-4">
                {gettext("No outgoing connections configured")}
              </p>
            <% else %>
              <.table_default id="sync-outgoing" fit wrapper_class="overflow-x-auto">
                <.table_default_header>
                  <.table_default_row>
                    <.table_default_header_cell lead>{gettext("Name")}</.table_default_header_cell>
                    <.table_default_header_cell priority={1}>
                      {gettext("Site URL")}
                    </.table_default_header_cell>
                    <.table_default_header_cell>{gettext("Status")}</.table_default_header_cell>
                    <.table_default_header_cell>{gettext("Actions")}</.table_default_header_cell>
                  </.table_default_row>
                </.table_default_header>
                <.table_default_body>
                  <%= for conn <- @sender_connections do %>
                    <.table_default_row>
                      <.table_default_cell lead class="font-semibold">
                        <div class="truncate" title={conn.name}>{conn.name}</div>
                      </.table_default_cell>
                      <.table_default_cell class="text-sm font-mono">
                        {conn.site_url}
                      </.table_default_cell>
                      <.table_default_cell>
                        <.connection_status_badge status={conn.status} />
                      </.table_default_cell>
                      <.table_default_cell>
                        <.connection_actions connection={conn} />
                      </.table_default_cell>
                    </.table_default_row>
                  <% end %>
                </.table_default_body>
              </.table_default>
            <% end %>
          </div>
        </div>
      <% end %>

      <%!-- Incoming Connections --%>
      <%= if @direction_filter != "sender" do %>
        <div class="card bg-base-100 shadow">
          <div class="card-body">
            <h2 class="card-title">
              <.icon name="hero-arrow-down-tray" class="w-5 h-5" /> {gettext("Incoming")}
              <span class="badge badge-ghost">{length(@receiver_connections)}</span>
            </h2>
            <p class="text-sm text-base-content/70 mb-4">
              {gettext("Sites this site can pull data from")}
            </p>

            <%= if Enum.empty?(@receiver_connections) do %>
              <p class="text-center text-base-content/50 py-4">
                {gettext("No incoming connections configured")}
              </p>
            <% else %>
              <.table_default id="sync-incoming" fit wrapper_class="overflow-x-auto">
                <.table_default_header>
                  <.table_default_row>
                    <.table_default_header_cell lead>
                      {gettext("Site URL")}
                    </.table_default_header_cell>
                    <.table_default_header_cell>{gettext("Status")}</.table_default_header_cell>
                    <.table_default_header_cell>{gettext("Actions")}</.table_default_header_cell>
                  </.table_default_row>
                </.table_default_header>
                <.table_default_body>
                  <%= for conn <- @receiver_connections do %>
                    <.table_default_row>
                      <.table_default_cell lead class="text-sm font-mono">
                        <div class="truncate" title={conn.site_url}>{conn.site_url}</div>
                      </.table_default_cell>
                      <.table_default_cell>
                        <%!-- An active connection shows what the sender reports; any
                               other shows its own status here, which is what gates it --%>
                        <.connection_status_badge status={
                          if conn.status == "active",
                            do: Map.get(@sender_statuses, conn.uuid, "loading"),
                            else: conn.status
                        } />
                      </.table_default_cell>
                      <.table_default_cell>
                        <.connection_actions
                          connection={conn}
                          sender_status={Map.get(@sender_statuses, conn.uuid)}
                        />
                      </.table_default_cell>
                    </.table_default_row>
                  <% end %>
                </.table_default_body>
              </.table_default>
            <% end %>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  @doc """
  The label of a connection status, in the reader's language: the stored
  statuses, and what a status fetch from the sender can come back as.
  Unknown values show as stored.
  """
  @spec status_label(String.t() | nil) :: String.t()
  def status_label("pending"), do: gettext("Pending")
  def status_label("active"), do: gettext("Active")
  def status_label("suspended"), do: gettext("Suspended")
  def status_label("revoked"), do: gettext("Revoked")
  def status_label("expired"), do: gettext("Expired")
  def status_label("loading"), do: gettext("Loading")
  def status_label("offline"), do: gettext("Offline")
  def status_label("not_found"), do: gettext("Not found")
  def status_label("error"), do: gettext("Error")
  def status_label(nil), do: ""
  def status_label(other) when is_binary(other), do: other

  defp direction_label("sender"), do: gettext("Sender")
  defp direction_label("receiver"), do: gettext("Receiver")
  defp direction_label(other), do: other

  defp strategy_label("skip"), do: gettext("Skip")
  defp strategy_label("overwrite"), do: gettext("Overwrite")
  defp strategy_label("merge"), do: gettext("Merge")
  defp strategy_label("append"), do: gettext("Append")
  defp strategy_label(other), do: other

  # The badge with its label translated here; core's own label is the
  # status with its underscores spaced, in English.
  attr :status, :string, required: true

  defp connection_status_badge(assigns) do
    ~H"""
    <.status_badge status={@status} label={status_label(@status)} />
    """
  end

  defp connection_actions(assigns) do
    # Default sender_status to nil if not provided
    assigns = assign_new(assigns, :sender_status, fn -> nil end)

    ~H"""
    <div class="flex gap-1">
      <%!-- Sync button only for receivers when sender status is active --%>
      <%= if @connection.direction == "receiver" and @sender_status == "active" do %>
        <button
          type="button"
          phx-click="start_sync"
          phx-value-uuid={@connection.uuid}
          phx-disable-with={gettext("Loading…")}
          class="btn btn-primary btn-xs tooltip tooltip-bottom"
          data-tip={gettext("Sync data")}
        >
          <.icon name="hero-arrow-path" class="w-4 h-4 hidden sm:inline" />
          <span class="sm:hidden whitespace-nowrap">{gettext("Sync data")}</span>
        </button>
      <% end %>
      <button
        type="button"
        phx-click="show_connection"
        phx-value-uuid={@connection.uuid}
        class="btn btn-ghost btn-xs tooltip tooltip-bottom"
        data-tip={gettext("View details")}
      >
        <.icon name="hero-eye" class="w-4 h-4 hidden sm:inline" />
        <span class="sm:hidden whitespace-nowrap">{gettext("View details")}</span>
      </button>
      <button
        type="button"
        phx-click="edit_connection"
        phx-value-uuid={@connection.uuid}
        class="btn btn-ghost btn-xs tooltip tooltip-bottom"
        data-tip={gettext("Edit")}
      >
        <.icon name="hero-pencil" class="w-4 h-4 hidden sm:inline" />
        <span class="sm:hidden whitespace-nowrap">{gettext("Edit")}</span>
      </button>
      <%!-- Delete/Sever connection button --%>
      <button
        type="button"
        phx-click="delete_connection"
        phx-value-uuid={@connection.uuid}
        phx-disable-with={gettext("Deleting…")}
        class="btn btn-error btn-xs tooltip tooltip-bottom"
        data-tip={
          if @connection.direction == "receiver",
            do: gettext("Sever connection"),
            else: gettext("Delete connection")
        }
        data-confirm={
          gettext(
            "Are you sure you want to delete this connection? You will need to set it up again."
          )
        }
      >
        <.icon name="hero-trash" class="w-4 h-4 hidden sm:inline" />
        <span class="sm:hidden whitespace-nowrap">
          <%= if @connection.direction == "receiver" do %>
            {gettext("Sever connection")}
          <% else %>
            {gettext("Delete connection")}
          <% end %>
        </span>
      </button>
      <%!-- A pending connection of either direction waits for an admin here:
           an incoming registration under "require approval" is created pending --%>
      <%= if @connection.status == "pending" do %>
        <button
          type="button"
          phx-click="approve_connection"
          phx-value-uuid={@connection.uuid}
          phx-disable-with={gettext("Approving…")}
          class="btn btn-success btn-xs tooltip tooltip-bottom"
          data-tip={gettext("Approve")}
        >
          <.icon name="hero-check" class="w-4 h-4 hidden sm:inline" />
          <span class="sm:hidden whitespace-nowrap">{gettext("Approve")}</span>
        </button>
      <% end %>
      <%!-- Other status controls only for sender connections (receivers sync from sender) --%>
      <%= if @connection.direction == "sender" do %>
        <%= if @connection.status == "active" do %>
          <button
            type="button"
            phx-click="suspend_connection"
            phx-value-uuid={@connection.uuid}
            phx-disable-with={gettext("Suspending…")}
            class="btn btn-warning btn-xs tooltip tooltip-bottom"
            data-tip={gettext("Suspend")}
          >
            <.icon name="hero-pause" class="w-4 h-4 hidden sm:inline" />
            <span class="sm:hidden whitespace-nowrap">{gettext("Suspend")}</span>
          </button>
        <% end %>
        <%= if @connection.status == "suspended" do %>
          <button
            type="button"
            phx-click="reactivate_connection"
            phx-value-uuid={@connection.uuid}
            phx-disable-with={gettext("Reactivating…")}
            class="btn btn-info btn-xs tooltip tooltip-bottom"
            data-tip={gettext("Reactivate")}
          >
            <.icon name="hero-play" class="w-4 h-4 hidden sm:inline" />
            <span class="sm:hidden whitespace-nowrap">{gettext("Reactivate")}</span>
          </button>
        <% end %>
      <% end %>
    </div>
    """
  end

  # ===========================================
  # FORM VIEW
  # ===========================================

  defp connection_form(assigns) do
    assigns =
      assigns
      |> assign_new(:connection, fn -> nil end)
      |> assign(:records_per_request, Connection.max_records_per_request_range())

    ~H"""
    <div class="card bg-base-100 shadow max-w-2xl mx-auto">
      <div class="card-body">
        <h2 class="card-title mb-4">
          <%= if @action == :new do %>
            {gettext("New Connection")}
          <% else %>
            {gettext("Edit Connection")}
          <% end %>
        </h2>

        <.form
          for={@form}
          phx-change="validate"
          phx-submit="save"
          class="space-y-6"
        >
          <%!-- Name Field --%>
          <.input
            field={@form[:name]}
            type="text"
            label={gettext("Name *")}
            placeholder={gettext("Production Server")}
            required
          />

          <%!-- Direction Field --%>
          <div>
            <label class="block text-sm font-medium mb-2">{gettext("Direction")}</label>
            <%= if @action == :new do %>
              <input type="hidden" name="connection[direction]" value="sender" />
              <div class="bg-base-200 rounded-lg p-3">
                <p class="font-semibold">{direction_label("sender")}</p>
                <p class="text-sm text-base-content/70">
                  {gettext("Allow remote site to pull data from here")}
                </p>
              </div>
              <p class="text-sm text-base-content/60 mt-1">
                {gettext("Incoming connections appear when a remote site connects")}
              </p>
            <% else %>
              <div class="bg-base-200 rounded-lg p-3">
                <p class="font-semibold">
                  {direction_label(Ecto.Changeset.get_field(@changeset, :direction))}
                </p>
              </div>
            <% end %>
          </div>

          <%!-- Site URL Field --%>
          <div>
            <.input
              field={@form[:site_url]}
              type="url"
              label={gettext("Site URL *")}
              placeholder="https://example.com"
              required
            />
            <p class="text-sm text-base-content/60 mt-1">
              {gettext("The URL of the remote site that will connect to pull data")}
            </p>
          </div>

          <%!-- Sender-specific settings --%>
          <%= if @action == :new or Ecto.Changeset.get_field(@changeset, :direction) == "sender" do %>
            <div>
              <.input
                field={@form[:max_records_per_request]}
                type="number"
                label={gettext("Records per request")}
                min={@records_per_request.first}
                max={@records_per_request.last}
              />
              <p class="text-sm text-base-content/60 mt-1">
                {gettext(
                  "The most rows the remote site gets in one answer. A table whose key has no cursor can only be pulled whole when it fits in this limit"
                )}
              </p>
            </div>
          <% end %>

          <%!-- Receiver-specific settings --%>
          <%= if Ecto.Changeset.get_field(@changeset, :direction) == "receiver" do %>
            <div class="divider">{gettext("Import Settings")}</div>

            <div>
              <label class="block text-sm font-medium mb-2">{gettext("Default Conflict Strategy")}</label>
              <label class="select w-full">
                <select name="connection[default_conflict_strategy]">
                  <option
                    value="skip"
                    selected={
                      Ecto.Changeset.get_field(@changeset, :default_conflict_strategy) == "skip"
                    }
                  >
                    {gettext("Skip - Don't overwrite existing records")}
                  </option>
                  <option
                    value="overwrite"
                    selected={
                      Ecto.Changeset.get_field(@changeset, :default_conflict_strategy) == "overwrite"
                    }
                  >
                    {gettext("Overwrite - Replace existing records")}
                  </option>
                  <option
                    value="merge"
                    selected={
                      Ecto.Changeset.get_field(@changeset, :default_conflict_strategy) == "merge"
                    }
                  >
                    {gettext("Merge - Combine with existing records")}
                  </option>
                </select>
              </label>
            </div>
          <% end %>

          <%!-- Actions --%>
          <div class="flex justify-end gap-2 pt-4">
            <button type="button" phx-click="cancel" class="btn btn-ghost">
              {gettext("Cancel")}
            </button>
            <button type="submit" class="btn btn-primary" phx-disable-with={gettext("Saving…")}>
              {if @action == :new, do: gettext("Create Connection"), else: gettext("Save Changes")}
            </button>
          </div>
        </.form>
      </div>
    </div>
    """
  end

  # ===========================================
  # DETAILS VIEW
  # ===========================================

  defp connection_details(assigns) do
    ~H"""
    <div class="card bg-base-100 shadow max-w-2xl mx-auto">
      <div class="card-body">
        <div class="flex justify-between items-start">
          <div>
            <h2 class="card-title">{@connection.name}</h2>
            <.connection_status_badge status={@connection.status} />
          </div>
          <div class="flex gap-2">
            <button
              type="button"
              phx-click="edit_connection"
              phx-value-uuid={@connection.uuid}
              class="btn btn-ghost btn-sm"
            >
              <.icon name="hero-pencil" class="w-4 h-4" /> {gettext("Edit")}
            </button>
          </div>
        </div>

        <div class="divider"></div>

        <%!-- Basic Info --%>
        <div class="grid grid-cols-2 gap-4">
          <div>
            <label class="text-sm text-base-content/70">{gettext("Direction")}</label>
            <p class="font-semibold">{direction_label(@connection.direction)}</p>
          </div>
          <div>
            <label class="text-sm text-base-content/70">{gettext("Site URL")}</label>
            <p class="font-mono text-sm">{@connection.site_url}</p>
          </div>
        </div>

        <%!-- Receiver Settings --%>
        <%= if @connection.direction == "receiver" do %>
          <div class="divider">{gettext("Import Settings")}</div>

          <div>
            <label class="text-sm text-base-content/70">{gettext("Conflict Strategy")}</label>
            <p>{strategy_label(@connection.default_conflict_strategy)}</p>
          </div>
        <% end %>

        <%!-- Statistics --%>
        <div class="divider">{gettext("Statistics")}</div>

        <div class="grid grid-cols-3 gap-4">
          <div>
            <label class="text-sm text-base-content/70">{gettext("Total Transfers")}</label>
            <p class="text-2xl font-bold">{@connection.total_transfers}</p>
          </div>
          <div>
            <label class="text-sm text-base-content/70">{gettext("Records Transferred")}</label>
            <p class="text-2xl font-bold">{@connection.total_records_transferred}</p>
          </div>
          <div>
            <label class="text-sm text-base-content/70">{gettext("Bytes Transferred")}</label>
            <p class="text-2xl font-bold">{format_bytes(@connection.total_bytes_transferred)}</p>
          </div>
        </div>

        <div class="grid grid-cols-2 gap-4 mt-4">
          <div>
            <label class="text-sm text-base-content/70">{gettext("Last Connected")}</label>
            <p>
              <%= if @connection.last_connected_at do %>
                {format_time_ago(@connection.last_connected_at)}
              <% else %>
                {gettext("Never")}
              <% end %>
            </p>
          </div>
          <div>
            <label class="text-sm text-base-content/70">{gettext("Last Transfer")}</label>
            <p>
              <%= if @connection.last_transfer_at do %>
                {format_time_ago(@connection.last_transfer_at)}
              <% else %>
                {gettext("Never")}
              <% end %>
            </p>
          </div>
        </div>

        <%!-- Actions --%>
        <div class="divider">{gettext("Actions")}</div>

        <div class="flex flex-wrap gap-2">
          <%!-- Status controls only for sender connections (receivers sync status from sender) --%>
          <%= if @connection.direction == "sender" do %>
            <%= if @connection.status == "active" do %>
              <button
                type="button"
                phx-click="suspend_connection"
                phx-value-uuid={@connection.uuid}
                phx-disable-with={gettext("Suspending…")}
                class="btn btn-warning btn-sm"
              >
                <.icon name="hero-pause" class="w-4 h-4" /> {gettext("Suspend")}
              </button>
            <% end %>

            <%= if @connection.status == "suspended" do %>
              <button
                type="button"
                phx-click="reactivate_connection"
                phx-value-uuid={@connection.uuid}
                phx-disable-with={gettext("Reactivating…")}
                class="btn btn-info btn-sm"
              >
                <.icon name="hero-play" class="w-4 h-4" /> {gettext("Reactivate")}
              </button>
            <% end %>
          <% end %>

          <%= if @connection.status not in ["revoked"] do %>
            <button
              type="button"
              phx-click="revoke_connection"
              phx-value-uuid={@connection.uuid}
              phx-disable-with={gettext("Revoking…")}
              class="btn btn-error btn-sm"
              data-confirm={gettext("Are you sure you want to revoke this connection?")}
            >
              <.icon name="hero-x-mark" class="w-4 h-4" /> {gettext("Revoke")}
            </button>
          <% end %>

          <button
            type="button"
            phx-click="delete_connection"
            phx-value-uuid={@connection.uuid}
            phx-disable-with={gettext("Deleting…")}
            class="btn btn-ghost btn-sm text-error"
            data-confirm={gettext("Are you sure you want to delete this connection?")}
          >
            <.icon name="hero-trash" class="w-4 h-4" /> {gettext("Delete")}
          </button>
        </div>

        <%!-- Back Button --%>
        <div class="card-actions justify-end pt-4">
          <button type="button" phx-click="cancel" class="btn btn-ghost">
            {gettext("Back to List")}
          </button>
        </div>
      </div>
    </div>
    """
  end

  # ===========================================
  # SYNC VIEW
  # ===========================================

  defp sync_view(assigns) do
    ~H"""
    <div class="card bg-base-100 shadow max-w-4xl mx-auto">
      <div class="card-body">
        <div class="flex justify-between items-start">
          <div>
            <h2 class="card-title">
              <.icon name="hero-arrow-path" class="w-6 h-6" /> {gettext("Sync Data")}
            </h2>
            <p class="text-sm text-base-content/70 mt-1">
              {gettext("Pull data from")} <span class="font-semibold">{@connection.name}</span>
            </p>
          </div>
          <button type="button" phx-click="cancel" class="btn btn-ghost btn-sm">
            <.icon name="hero-x-mark" class="w-4 h-4" /> {gettext("Close")}
          </button>
        </div>

        <%!-- Tab Navigation: core's <.nav_tabs>. `to_string/1` because the
             assign is an atom and the component compares string ids. --%>
        <.nav_tabs
          variant={:border}
          class="mb-4"
          active_tab={to_string(@active_tab)}
          on_change="switch_sync_tab"
          tabs={[
            %{id: "bulk", label: gettext("Bulk Transfer"), icon: "hero-table-cells"},
            %{
              id: "details",
              label: gettext("Precise Transfer"),
              icon: "hero-adjustments-horizontal"
            }
          ]}
        />

        <%!-- The sender answered 429: the request waits and is sent again --%>
        <div :if={@rate_limited} id="sync-rate-limited" class="alert alert-info mb-4">
          <span class="loading loading-spinner loading-sm"></span>
          <span>
            {gettext("Rate limited by the sender, retrying in %{seconds} s",
              seconds: @rate_limited.seconds
            )}
          </span>
        </div>

        <%!-- Error State --%>
        <%= if @error do %>
          <div class="alert alert-error mb-4">
            <.icon name="hero-exclamation-circle" class="w-5 h-5" />
            <span>{@error}</span>
            <button
              type="button"
              phx-click="refresh_tables"
              phx-disable-with={gettext("Loading…")}
              class="btn btn-sm btn-ghost"
            >
              {gettext("Retry")}
            </button>
          </div>
        <% end %>

        <%!-- The sender's download password. The value is never rendered
             back: the field is empty on every render. --%>
        <%= if @password_needed do %>
          <form
            id="sync-password-form"
            phx-submit="set_sync_password"
            class="flex flex-wrap items-end gap-2 mb-4"
          >
            <label class="flex flex-col gap-1">
              <span class="text-sm font-medium">{gettext("Download password")}</span>
              <input
                type="password"
                name="password"
                value=""
                autocomplete="off"
                required
                class="input input-bordered"
              />
            </label>
            <button type="submit" class="btn btn-primary" phx-disable-with={gettext("Loading…")}>
              {gettext("Continue")}
            </button>
            <p class="basis-full text-sm text-base-content/60">
              {gettext(
                "Set on the sending site for this connection. It is used for this page only and is not stored"
              )}
            </p>
          </form>
        <% end %>

        <%!-- Loading State --%>
        <%= if @loading do %>
          <div class="flex flex-col items-center justify-center py-12">
            <span class="loading loading-spinner loading-lg text-primary"></span>
            <p class="mt-4 text-base-content/70">{gettext("Fetching available tables…")}</p>
          </div>
        <% else %>
          <%= if @active_tab == :bulk do %>
            <%!-- ========== BULK TRANSFER TAB ========== --%>
            <%= if @progress && Map.get(@progress, :status) == :completed do %>
              <% has_errors = sync_has_errors?(@progress) %>
              <div class="flex flex-col items-center justify-center py-12">
                <%= if has_errors do %>
                  <div class="text-6xl mb-4">⚠️</div>
                  <h3 class="text-2xl font-bold text-warning mb-4">
                    {gettext("Sync Completed with Errors")}
                  </h3>
                <% else %>
                  <div class="text-6xl mb-4">🎉</div>
                  <h3 class="text-2xl font-bold text-success mb-4">{gettext("Sync Complete!")}</h3>
                <% end %>

                <%= if Map.get(@progress, :retry_pass, 0) > 0 do %>
                  <p class="text-sm text-base-content/60 mb-4">
                    {ngettext(
                      "Auto-retried %{count} time to resolve dependencies",
                      "Auto-retried %{count} times to resolve dependencies",
                      Map.get(@progress, :retry_pass, 0)
                    )}
                  </p>
                <% end %>

                <%!-- Per-table results --%>
                <div class="w-full max-w-lg mb-6">
                  <table class="table table-sm w-full">
                    <thead>
                      <tr>
                        <th>{gettext("Table")}</th>
                        <th class="text-right">{gettext("Imported")}</th>
                        <th class="text-right">{gettext("Skipped")}</th>
                        <th class="text-right">{gettext("Errors")}</th>
                      </tr>
                    </thead>
                    <tbody>
                      <%= for tr <- Map.get(@progress, :table_results, []) do %>
                        <tr>
                          <td class="font-mono text-xs">
                            {tr.table}
                            {if Map.get(tr, :retried), do: " ↻"}
                            <.table_error_line table_result={tr} />
                          </td>
                          <td class="text-right">
                            <span class={
                              if tr.imported > 0, do: "text-success font-semibold", else: ""
                            }>
                              {tr.imported}
                            </span>
                          </td>
                          <td class="text-right">
                            <span class={if tr.skipped > 0, do: "text-warning", else: ""}>
                              {tr.skipped}
                            </span>
                          </td>
                          <td class="text-right">
                            <%= if tr.errors > 0 do %>
                              <span
                                class="text-error font-semibold tooltip tooltip-left"
                                data-tip={tr.error_message}
                              >
                                {tr.errors}
                              </span>
                            <% else %>
                              0
                            <% end %>
                          </td>
                        </tr>
                      <% end %>
                    </tbody>
                    <tfoot>
                      <tr class="font-semibold">
                        <td>{gettext("Total")}</td>
                        <td class="text-right text-success">
                          {format_number(@progress.records_fetched)}
                        </td>
                        <td class="text-right text-warning">
                          {format_number(Map.get(@progress, :records_skipped, 0))}
                        </td>
                        <td class="text-right text-error">
                          {format_number(Map.get(@progress, :records_errors, 0))}
                        </td>
                      </tr>
                    </tfoot>
                  </table>
                </div>

                <button type="button" phx-click="cancel" class="btn btn-primary">
                  {gettext("Done")}
                </button>
              </div>
            <% else %>
              <%= if @sync_in_progress do %>
                <div class="flex flex-col items-center justify-center py-12">
                  <span class="loading loading-spinner loading-lg text-primary"></span>
                  <%= if @progress do %>
                    <p class="mt-4 font-semibold">
                      <%= if Map.get(@progress, :status) == :retrying do %>
                        {gettext("Retry pass %{pass} — %{current}/%{total}",
                          pass: Map.get(@progress, :retry_pass, 1),
                          current: @progress.current,
                          total: @progress.total
                        )}
                      <% else %>
                        {gettext("Syncing %{current}/%{total}",
                          current: @progress.current,
                          total: @progress.total
                        )}
                      <% end %>
                    </p>
                    <p class="text-base-content/70">
                      <%= if @progress.table do %>
                        {gettext("Processing:")} <span class="font-mono">{@progress.table}</span>
                      <% else %>
                        {gettext("Preparing…")}
                      <% end %>
                    </p>
                  <% end %>
                </div>
              <% else %>
                <%= if Enum.empty?(@tables) do %>
                  <div class="text-center py-8 text-base-content/50">
                    <.icon name="hero-table-cells" class="w-12 h-12 mx-auto mb-2 opacity-30" />
                    <p>{gettext("No tables available for sync")}</p>
                  </div>
                <% else %>
                  <%!-- Legend --%>
                  <div class="bg-base-200 rounded-lg p-3 mb-4 text-sm">
                    <div class="flex flex-wrap gap-x-6 gap-y-1 items-center">
                      <span class="text-base-content/70">{gettext("Record counts:")}</span>
                      <span>
                        <span class="font-semibold text-primary">{gettext("Sender")}</span>
                        = {gettext("remote data")}
                      </span>
                      <span>
                        <span class="font-semibold text-success">{gettext("Local")}</span>
                        = {gettext("your database")}
                      </span>
                      <span class="badge badge-warning badge-sm gap-1">
                        <.icon name="hero-exclamation-triangle" class="w-3 h-3" />
                        = {gettext("differs")}
                      </span>
                    </div>
                  </div>

                  <%!-- Selection buttons and conflict strategy --%>
                  <div class="flex flex-wrap gap-4 items-center justify-between mb-4">
                    <div class="flex gap-2 flex-wrap">
                      <button type="button" phx-click="select_all_tables" class="btn btn-ghost btn-xs">
                        {gettext("Select All")}
                      </button>
                      <button
                        type="button"
                        phx-click="deselect_all_tables"
                        class="btn btn-ghost btn-xs"
                      >
                        {gettext("Deselect All")}
                      </button>
                      <button
                        type="button"
                        phx-click="select_different_tables"
                        class="btn btn-ghost btn-xs"
                      >
                        {gettext("Select Different")}
                      </button>
                      <span class="text-sm text-base-content/70 ml-2">
                        {gettext("%{selected} of %{total} selected",
                          selected: MapSet.size(@selected_tables),
                          total: length(@tables)
                        )}
                      </span>
                    </div>

                    <form
                      phx-change="change_conflict_strategy"
                      class="fieldset flex-row items-center gap-2"
                    >
                      <span class="fieldset-legend font-semibold text-sm">{gettext("Conflict:")}</span>
                      <label class="select select-sm">
                        <select name="strategy">
                          <option
                            :for={strategy <- ~w(skip overwrite merge append)}
                            value={strategy}
                            selected={@conflict_strategy == strategy}
                          >
                            {strategy_label(strategy)}
                          </option>
                        </select>
                      </label>
                    </form>
                  </div>

                  <div class="overflow-x-auto">
                    <table class="table table-sm">
                      <thead>
                        <tr>
                          <th>
                            <button
                              type="button"
                              phx-click="toggle_all_tables"
                              class="btn btn-ghost btn-xs"
                            >
                              <%= if MapSet.size(@selected_tables) == length(@tables) do %>
                                <.icon name="hero-check-circle" class="w-4 h-4 text-primary" />
                              <% else %>
                                <.icon name="hero-stop" class="w-4 h-4" />
                              <% end %>
                            </button>
                          </th>
                          <th>{gettext("Table")}</th>
                          <th class="text-right">{gettext("Sender")}</th>
                          <th class="text-right">{gettext("Local")}</th>
                          <th class="text-right">{gettext("Size")}</th>
                          <th class="text-center">{gettext("Checksum")}</th>
                          <th class="text-center">{gettext("Status")}</th>
                        </tr>
                      </thead>
                      <tbody>
                        <%= for table <- @tables do %>
                          <% table_name = get_table_field(table, :name) %>
                          <% is_selected = MapSet.member?(@selected_tables, table_name) %>
                          <% is_suggested = MapSet.member?(@suggested_tables, table_name) %>
                          <% local_count = Map.get(@local_counts, table_name) %>
                          <% local_checksum = Map.get(@local_checksums, table_name) %>
                          <% sender_checksum = Map.get(table, :checksum) || Map.get(table, "checksum") %>
                          <tr class={
                            cond do
                              is_selected -> "bg-primary/10"
                              is_suggested -> "bg-warning/10"
                              true -> ""
                            end
                          }>
                            <td>
                              <button
                                type="button"
                                phx-click="toggle_table"
                                phx-value-table={table_name}
                                class="btn btn-ghost btn-xs"
                              >
                                <%= if is_selected do %>
                                  <.icon name="hero-check-circle" class="w-4 h-4 text-primary" />
                                <% else %>
                                  <.icon name="hero-stop" class="w-4 h-4" />
                                <% end %>
                              </button>
                            </td>
                            <td class="font-mono text-sm">
                              {table_name}
                              <%= if is_suggested do %>
                                <span
                                  class="ml-1 text-warning text-xs tooltip tooltip-right"
                                  data-tip={gettext("Used by selected tables — consider including")}
                                >
                                  ⚠
                                </span>
                              <% end %>
                            </td>
                            <td class="text-right">{format_number(table.row_count || 0)}</td>
                            <td class="text-right">
                              <%= if local_count do %>
                                {format_number(local_count)}
                              <% else %>
                                <span class="text-base-content/50">—</span>
                              <% end %>
                            </td>
                            <td class="text-right text-base-content/70">
                              {format_bytes(table.size_bytes || 0)}
                            </td>
                            <td class="text-center font-mono text-xs text-base-content/50">
                              <% short_sender = format_checksum(sender_checksum) %>
                              <% short_local = format_checksum(local_checksum) %>
                              <% cs_match = checksums_match?(sender_checksum, local_checksum) %>
                              <span class={if cs_match, do: "text-success", else: "text-warning"}>
                                {short_sender}
                              </span>
                              /
                              <span class={if cs_match, do: "text-success", else: "text-warning"}>
                                {short_local}
                              </span>
                            </td>
                            <td class="text-center">
                              <% sender_count = table.row_count || 0 %>
                              <% data_matches =
                                cond do
                                  checksums_match?(sender_checksum, local_checksum) ->
                                    true

                                  checksums_comparable?(sender_checksum, local_checksum) ->
                                    false

                                  true ->
                                    local_count == sender_count
                                end %>
                              <%= cond do %>
                                <% local_count == nil -> %>
                                  <span class="badge badge-info badge-sm gap-1">
                                    <.icon name="hero-plus-circle-mini" class="w-3 h-3" /> {gettext(
                                      "New"
                                    )}
                                  </span>
                                <% data_matches -> %>
                                  <span class="badge badge-success badge-sm gap-1">
                                    <.icon name="hero-check-circle-mini" class="w-3 h-3" /> {gettext(
                                      "Match"
                                    )}
                                  </span>
                                <% true -> %>
                                  <span class="badge badge-warning badge-sm gap-1">
                                    <.icon name="hero-exclamation-triangle-mini" class="w-3 h-3" />
                                    <%= if local_count != sender_count do %>
                                      {gettext("%{count} diff",
                                        count: abs(sender_count - local_count)
                                      )}
                                    <% else %>
                                      {gettext("Modified")}
                                    <% end %>
                                  </span>
                              <% end %>
                            </td>
                          </tr>
                        <% end %>
                      </tbody>
                    </table>
                  </div>

                  <%!-- Summary Stats --%>
                  <div class="mt-4 pt-4 border-t border-base-300">
                    <div class="flex flex-wrap gap-4 text-sm">
                      <.table_summary_stat
                        label={gettext("New tables")}
                        count={count_new_tables(@tables, @local_counts)}
                        color="info"
                      />
                      <.table_summary_stat
                        label={gettext("Different")}
                        count={count_different_tables(@tables, @local_counts, @local_checksums)}
                        color="warning"
                      />
                      <.table_summary_stat
                        label={gettext("Match")}
                        count={count_same_tables(@tables, @local_counts, @local_checksums)}
                        color="success"
                      />
                    </div>
                  </div>

                  <div class="flex justify-between items-center mt-4">
                    <div class="text-sm text-base-content/70">
                      {ngettext(
                        "%{count} table selected",
                        "%{count} tables selected",
                        MapSet.size(@selected_tables)
                      )}
                    </div>
                    <button
                      type="button"
                      phx-click="execute_sync"
                      class="btn btn-primary"
                      disabled={MapSet.size(@selected_tables) == 0}
                    >
                      <.icon name="hero-arrow-down-tray" class="w-4 h-4" />
                      {ngettext(
                        "Pull %{count} Table",
                        "Pull %{count} Tables",
                        MapSet.size(@selected_tables)
                      )}
                    </button>
                  </div>

                  <div class="text-xs text-base-content/50 mt-3 space-y-1">
                    <p>
                      <span class="inline-block w-3 h-3 bg-primary/10 rounded mr-1 align-middle"></span>
                      <span class="font-semibold">{gettext("Selected")}</span>
                      {gettext(
                        "— tables that will be synced. Dependencies (via foreign keys) are auto-selected."
                      )}
                    </p>
                    <p>
                      <span class="inline-block w-3 h-3 bg-warning/10 rounded mr-1 align-middle"></span>
                      <span class="font-semibold">{gettext("Suggested")}</span>
                      {gettext(
                        "— tables that reference selected tables. Consider including them for data to function correctly."
                      )}
                    </p>
                  </div>
                <% end %>
              <% end %>
            <% end %>
          <% else %>
            <%!-- ========== PRECISE TRANSFER TAB ========== --%>
            <%= if @progress && Map.get(@progress, :status) == :completed do %>
              <% has_errors = sync_has_errors?(@progress) %>
              <div class="flex flex-col items-center justify-center py-12">
                <%= if has_errors do %>
                  <div class="text-6xl mb-4">⚠️</div>
                  <h3 class="text-2xl font-bold text-warning mb-4">
                    {gettext("Transfer Completed with Errors")}
                  </h3>
                <% else %>
                  <div class="text-6xl mb-4">🎉</div>
                  <h3 class="text-2xl font-bold text-success mb-4">
                    {gettext("Transfer Complete!")}
                  </h3>
                <% end %>

                <%!-- Per-table results --%>
                <div class="w-full max-w-lg mb-6">
                  <table class="table table-sm w-full">
                    <thead>
                      <tr>
                        <th>{gettext("Table")}</th>
                        <th class="text-right">{gettext("Imported")}</th>
                        <th class="text-right">{gettext("Skipped")}</th>
                        <th class="text-right">{gettext("Errors")}</th>
                      </tr>
                    </thead>
                    <tbody>
                      <%= for tr <- Map.get(@progress, :table_results, []) do %>
                        <tr>
                          <td class="font-mono text-xs">
                            {tr.table}
                            <.table_error_line table_result={tr} />
                          </td>
                          <td class="text-right">
                            <span class={
                              if tr.imported > 0, do: "text-success font-semibold", else: ""
                            }>
                              {tr.imported}
                            </span>
                          </td>
                          <td class="text-right">
                            <span class={if tr.skipped > 0, do: "text-warning", else: ""}>
                              {tr.skipped}
                            </span>
                          </td>
                          <td class="text-right">
                            <%= if tr.errors > 0 do %>
                              <span
                                class="text-error font-semibold tooltip tooltip-left"
                                data-tip={tr.error_message}
                              >
                                {tr.errors}
                              </span>
                            <% else %>
                              0
                            <% end %>
                          </td>
                        </tr>
                      <% end %>
                    </tbody>
                    <tfoot>
                      <tr class="font-semibold">
                        <td>{gettext("Total")}</td>
                        <td class="text-right text-success">
                          {format_number(@progress.records_fetched || 0)}
                        </td>
                        <td class="text-right text-warning">
                          {format_number(Map.get(@progress, :records_skipped, 0))}
                        </td>
                        <td class="text-right text-error">
                          {format_number(Map.get(@progress, :records_errors, 0))}
                        </td>
                      </tr>
                    </tfoot>
                  </table>
                </div>

                <button type="button" phx-click="cancel" class="btn btn-primary">
                  {gettext("Done")}
                </button>
              </div>
            <% else %>
              <div class="space-y-4">
                <form phx-change="select_detail_table" class="fieldset">
                  <label class="label">
                    <span class="fieldset-legend font-semibold">{gettext("Select Table")}</span>
                  </label>
                  <label class="select w-full max-w-md">
                    <select name="table">
                      <option value="">{gettext("-- Select a table --")}</option>
                      <%= for table <- @tables do %>
                        <% table_name =
                          if is_map(table), do: get_table_field(table, :name), else: table %>
                        <% sender_count =
                          if is_map(table), do: table.row_count || table["row_count"] || 0, else: 0 %>
                        <option value={table_name} selected={@selected_detail_table == table_name}>
                          {gettext("%{table} (%{count} records)",
                            table: table_name,
                            count: format_number(sender_count)
                          )}
                        </option>
                      <% end %>
                    </select>
                  </label>
                </form>

                <%= if @selected_detail_table do %>
                  <%= if @loading_schema do %>
                    <div class="flex items-center gap-2 text-base-content/70">
                      <span class="loading loading-spinner loading-sm"></span>
                      <span>{gettext("Loading table schema…")}</span>
                    </div>
                  <% else %>
                    <div class="bg-base-200 rounded-lg p-4">
                      <h3 class="font-semibold font-mono">{@selected_detail_table}</h3>
                      <% local_count = Map.get(@local_counts, @selected_detail_table) %>
                      <% table_info =
                        Enum.find(@tables, fn t -> (t.name || t["name"]) == @selected_detail_table end) %>
                      <% sender_count =
                        if table_info,
                          do: table_info.row_count || table_info["row_count"] || 0,
                          else: 0 %>
                      <div class="text-sm text-base-content/70 mt-1">
                        {gettext("Sender:")}
                        <span class="font-semibold text-primary">{format_number(sender_count)}</span>
                        {gettext("records")}
                        <%= if local_count do %>
                          | {gettext("Local:")}
                          <span class="font-semibold text-success">{format_number(local_count)}</span>
                          {gettext("records")}
                        <% else %>
                          | <span class="badge badge-info badge-sm">{gettext("New table")}</span>
                        <% end %>
                      </div>
                    </div>

                    <%!-- Table Schema Display --%>
                    <%= if @detail_table_schema do %>
                      <% schema_columns = get_schema_columns(@detail_table_schema) %>
                      <%= if length(schema_columns) > 0 do %>
                        <div class="bg-base-100 border border-base-300 rounded-lg p-4">
                          <h4 class="font-semibold text-sm mb-3">{gettext("Table Schema")}</h4>
                          <div class="overflow-x-auto max-h-48">
                            <table class="table table-xs">
                              <thead>
                                <tr>
                                  <th>{gettext("Column")}</th>
                                  <th>{gettext("Type")}</th>
                                  <th>{gettext("Nullable")}</th>
                                  <th>{gettext("Default")}</th>
                                </tr>
                              </thead>
                              <tbody>
                                <%= for col <- schema_columns do %>
                                  <tr>
                                    <td class="font-mono text-xs">
                                      {col["name"] || col[:name]}
                                      <%= if col["primary_key"] || col[:primary_key] do %>
                                        <span class="badge badge-primary badge-xs ml-1">{gettext("PK")}</span>
                                      <% end %>
                                    </td>
                                    <td class="text-xs text-base-content/70">
                                      {col["type"] || col[:type]}
                                    </td>
                                    <td class="text-xs">
                                      {if col["nullable"] || col[:nullable], do: "Yes", else: "No"}
                                    </td>
                                    <td class="text-xs font-mono text-base-content/50">
                                      {col["default"] || col[:default] || "-"}
                                    </td>
                                  </tr>
                                <% end %>
                              </tbody>
                            </table>
                          </div>
                        </div>
                      <% end %>
                    <% end %>

                    <%!-- Create Table Button (when table doesn't exist locally) --%>
                    <%= if not @local_table_exists do %>
                      <div class="alert alert-warning">
                        <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
                        <div>
                          <h3 class="font-bold">{gettext("Table doesn't exist locally")}</h3>
                          <p class="text-sm">
                            <code class="font-mono">{@selected_detail_table}</code>
                            {gettext(
                              "doesn't exist in your local database. Create it first to transfer data."
                            )}
                          </p>
                        </div>
                        <button
                          type="button"
                          phx-click="create_detail_table"
                          class="btn btn-sm btn-primary"
                          disabled={@creating_table or is_nil(@detail_table_schema)}
                        >
                          <%= if @creating_table do %>
                            <span class="loading loading-spinner loading-xs"></span> {gettext(
                              "Creating…"
                            )}
                          <% else %>
                            <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Create Table")}
                          <% end %>
                        </button>
                      </div>
                    <% end %>

                    <form phx-change="update_detail_filter" class="space-y-3">
                      <label class="label">
                        <span class="fieldset-legend font-semibold">{gettext("Filter Records")}</span>
                      </label>
                      <div class="flex flex-wrap gap-4">
                        <label class="flex items-center gap-2 cursor-pointer">
                          <input
                            type="radio"
                            name="mode"
                            value="all"
                            class="radio radio-primary radio-sm"
                            checked={@detail_filter.mode == :all}
                          />
                          <span>{gettext("All records")}</span>
                        </label>
                        <label class="flex items-center gap-2 cursor-pointer">
                          <input
                            type="radio"
                            name="mode"
                            value="ids"
                            class="radio radio-primary radio-sm"
                            checked={@detail_filter.mode == :ids}
                          />
                          <span>{gettext("Specific IDs")}</span>
                        </label>
                        <label class="flex items-center gap-2 cursor-pointer">
                          <input
                            type="radio"
                            name="mode"
                            value="range"
                            class="radio radio-primary radio-sm"
                            checked={@detail_filter.mode == :range}
                          />
                          <span>{gettext("ID Range")}</span>
                        </label>
                      </div>
                      <%= if @detail_filter.mode == :ids do %>
                        <input
                          type="text"
                          name="ids"
                          value={@detail_filter.ids}
                          class="input w-full"
                          placeholder={gettext("Enter IDs (e.g., 1,2,3)")}
                        />
                      <% end %>
                      <%= if @detail_filter.mode == :range do %>
                        <div class="flex gap-2 items-center">
                          <input
                            type="number"
                            name="range_start"
                            value={@detail_filter.range_start}
                            class="input w-32"
                            placeholder={gettext("From")}
                          />
                          <span>{gettext("to")}</span>
                          <input
                            type="number"
                            name="range_end"
                            value={@detail_filter.range_end}
                            class="input w-32"
                            placeholder={gettext("To")}
                          />
                        </div>
                      <% end %>
                    </form>

                    <%!-- Preview Button. A table-records answer is a download on
                         the sender, so a preview is only ever asked for here,
                         on a click: never on mount, on selecting a table or on
                         a refresh. --%>
                    <div class="flex flex-wrap items-center gap-2">
                      <button
                        type="button"
                        id="preview-detail-records"
                        phx-click="preview_detail_records"
                        phx-disable-with={gettext("Loading…")}
                        class="btn btn-outline btn-sm"
                        disabled={@loading_preview}
                      >
                        <%= if @loading_preview do %>
                          <span class="loading loading-spinner loading-sm"></span>
                        <% else %>
                          <.icon name="hero-eye" class="w-4 h-4" />
                        <% end %>
                        {gettext("Preview rows")}
                      </button>
                      <span class="text-xs text-base-content/60">
                        {gettext("A preview counts as one download on the sending site.")}
                      </span>
                    </div>

                    <%!-- Preview Results --%>
                    <%= if @detail_preview do %>
                      <div class="bg-base-100 border border-base-300 rounded-lg p-4">
                        <p class="text-sm font-semibold mb-2">
                          {ngettext(
                            "Preview (%{count} matching record)",
                            "Preview (%{count} matching records)",
                            @detail_preview.total
                          )}
                        </p>
                        <%= if length(@detail_preview.records) > 0 do %>
                          <div class="overflow-x-auto max-h-64">
                            <table class="table table-xs">
                              <thead>
                                <tr>
                                  <%= for key <- Map.keys(List.first(@detail_preview.records)) |> Enum.sort() |> Enum.take(6) do %>
                                    <th class="text-xs">{key}</th>
                                  <% end %>
                                </tr>
                              </thead>
                              <tbody>
                                <%= for record <- @detail_preview.records do %>
                                  <tr>
                                    <%= for key <- Map.keys(record) |> Enum.sort() |> Enum.take(6) do %>
                                      <td class="text-xs font-mono max-w-32 truncate">
                                        {inspect(Map.get(record, key)) |> String.slice(0, 50)}
                                      </td>
                                    <% end %>
                                  </tr>
                                <% end %>
                              </tbody>
                            </table>
                          </div>
                          <%= if @detail_preview.total > 10 do %>
                            <p class="text-xs text-base-content/50 mt-2">
                              {gettext("Showing first 10 of %{total} records",
                                total: @detail_preview.total
                              )}
                            </p>
                          <% end %>
                        <% else %>
                          <div class="alert alert-warning">
                            <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
                            <span>{gettext("No records match your filter criteria.")}</span>
                          </div>
                        <% end %>
                      </div>
                    <% end %>

                    <form phx-change="change_conflict_strategy" class="fieldset">
                      <label class="label">
                        <span class="fieldset-legend font-semibold">{gettext("Conflict Strategy")}</span>
                      </label>
                      <label class="select w-full max-w-xs">
                        <select name="strategy">
                          <option
                            :for={strategy <- ~w(skip overwrite merge append)}
                            value={strategy}
                            selected={@conflict_strategy == strategy}
                          >
                            {strategy_label(strategy)}
                          </option>
                        </select>
                      </label>
                    </form>

                    <div class="flex justify-end">
                      <button
                        type="button"
                        phx-click="transfer_detail_table"
                        class="btn btn-primary"
                        disabled={@sync_in_progress or not @local_table_exists}
                      >
                        <%= if @sync_in_progress do %>
                          <span class="loading loading-spinner loading-sm"></span> {gettext(
                            "Transferring…"
                          )}
                        <% else %>
                          <.icon name="hero-arrow-down-tray" class="w-4 h-4" />
                          {gettext("Transfer %{table}", table: @selected_detail_table)}
                        <% end %>
                      </button>
                    </div>
                  <% end %>
                <% else %>
                  <div class="text-center py-8 text-base-content/50">
                    <.icon name="hero-table-cells" class="w-12 h-12 mx-auto mb-2 opacity-30" />
                    <p>{gettext("Select a table above to view details and transfer options")}</p>
                  </div>
                <% end %>
              </div>
            <% end %>
          <% end %>
        <% end %>
      </div>
    </div>
    """
  end

  # ===========================================
  # HELPER COMPONENTS
  # ===========================================

  # ===========================================
  # HELPER FUNCTIONS
  # ===========================================

  # Core's: the date itself, in the page's language, from a week back.
  defp format_time_ago(datetime), do: UtilsDate.ago(datetime)

  @doc false
  # Public so tests can pin it: `size_bytes` comes from the sender, so a
  # value that is not a number renders as a dash instead of raising.
  def format_bytes(bytes) when is_nil(bytes) or bytes == 0, do: "0 B"

  # Past a Postgres bigint it is no table's size, and past a float's range the
  # division into units raises.
  def format_bytes(bytes) when is_integer(bytes) and bytes > 9_223_372_036_854_775_807,
    do: "—"

  def format_bytes(bytes), do: Format.bytes(bytes, unknown: "—")

  # Header bar: `Sync / Connections`, and under that `New connection`,
  # the record's name (on show and edit), or `Sync data`. Crumbs use `patch` because
  # every level is this LiveView. A deep-linked show/edit/sync stays on the
  # list trail until the socket connects — the record name needs a query,
  # and that query is gated on `connected?/1`.
  defp assign_trail(socket, view) when view != :edit do
    socket
    |> assign(:page_heading, nil)
    |> assign(:page_heading_path, nil)
    |> assign_view_trail(view)
  end

  # The edit view names the connection: the header shows its name, linked to
  # its show view, and the browser tab reads "Edit <name>"; the trail stops at
  # the list. A save patches back to the list, so the name cannot go stale.
  defp assign_trail(socket, :edit) do
    connection = socket.assigns.selected_connection

    name =
      case connection.name && String.trim(connection.name) do
        blank when blank in [nil, ""] -> gettext("Untitled")
        _ -> connection.name
      end

    socket
    |> assign(:page_title, gettext("Edit %{name}", name: name))
    |> assign(:page_heading, name)
    |> assign(:page_heading_path, connection_patch(socket, "show", connection.uuid))
    |> assign(:page_crumbs, [connections_crumb(socket)])
  end

  defp assign_view_trail(socket, :list) do
    socket
    |> assign(:page_title, gettext("Connections"))
    |> assign(:page_crumbs, [])
  end

  defp assign_view_trail(socket, :new) do
    socket
    |> assign(:page_title, gettext("New connection"))
    |> assign(:page_crumbs, [connections_crumb(socket)])
  end

  defp assign_view_trail(socket, :show) do
    connection = socket.assigns.selected_connection

    socket
    |> assign(:page_title, connection.name)
    |> assign(:page_crumbs, [connections_crumb(socket)])
  end

  defp assign_view_trail(socket, :sync) do
    connection = socket.assigns.selected_connection

    socket
    |> assign(:page_title, gettext("Sync data"))
    |> assign(:page_crumbs, [
      connections_crumb(socket),
      %{label: connection.name, patch: connection_patch(socket, "show", connection.uuid)}
    ])
  end

  defp connections_crumb(socket) do
    %{
      label: gettext("Connections"),
      patch: path_with_params(socket, "/admin/sync/connections", %{})
    }
  end

  defp connection_patch(socket, action, uuid) do
    path_with_params(socket, "/admin/sync/connections", %{action: action, id: uuid})
  end

  defp path_with_params(socket, base_path, params) when map_size(params) == 0 do
    Routes.path(base_path, locale: socket.assigns.current_locale)
  end

  defp path_with_params(socket, base_path, params) do
    query_string = URI.encode_query(params)
    "#{Routes.path(base_path, locale: socket.assigns.current_locale)}?#{query_string}"
  end

  defp format_number(num) when is_integer(num), do: Number.format(num, locale: :current)

  defp format_number(num), do: "#{num}"

  # IDs as typed: a whole integer stays an integer, anything else (a uuid,
  # a text key) is sent as the string. Integer.parse/1 alone would read
  # "01923abc-…" as 1923 and drop a uuid that starts with a letter.
  defp parse_id_list(ids_string) when is_binary(ids_string) do
    ids_string
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&parse_id/1)
  end

  defp parse_id_list(_), do: []

  @doc false
  def parse_id(id) do
    case Integer.parse(id) do
      # "007" and "+5" stay strings: in a text key they are different ids
      # from 7 and 5. An integer key refuses a string id as an invalid
      # filter, which beats reading it as another row.
      {int, ""} -> if Integer.to_string(int) == id, do: int, else: id
      _ -> id
    end
  end

  # A range bound: blank is open, a whole integer is the bound, anything
  # else goes as typed and is refused as an invalid filter.
  defp parse_int(val) when is_binary(val) do
    case String.trim(val) do
      "" -> nil
      trimmed -> parse_id(trimmed)
    end
  end

  defp parse_int(val) when is_integer(val), do: val
  defp parse_int(_), do: nil

  # Get schema columns, handling both atom and string keys
  defp get_schema_columns(nil), do: []

  defp get_schema_columns(schema) when is_map(schema) do
    Map.get(schema, :columns) || Map.get(schema, "columns") || []
  end

  defp get_schema_columns(_), do: []

  # Table summary stat component
  defp table_summary_stat(assigns) do
    ~H"""
    <div class="flex items-center gap-2">
      <span class={"badge badge-#{@color} badge-sm"}>{@count}</span>
      <span class="text-base-content/70">{@label}</span>
    </div>
    """
  end

  # Count tables that don't exist locally
  defp count_new_tables(tables, local_counts) do
    Enum.count(tables, fn table ->
      name = get_table_field(table, :name)
      not Map.has_key?(local_counts, name)
    end)
  end

  # Count tables with different data (by checksum, fallback to count)
  defp count_different_tables(tables, local_counts, local_checksums) do
    Enum.count(tables, fn table ->
      name = get_table_field(table, :name)
      local_count = Map.get(local_counts, name)

      if is_nil(local_count) do
        false
      else
        not table_data_matches?(table, local_count, local_checksums)
      end
    end)
  end

  # Count tables that match (by checksum, fallback to count)
  defp count_same_tables(tables, local_counts, local_checksums) do
    Enum.count(tables, fn table ->
      name = get_table_field(table, :name)
      local_count = Map.get(local_counts, name)

      if is_nil(local_count) do
        false
      else
        table_data_matches?(table, local_count, local_checksums)
      end
    end)
  end

  defp table_data_matches?(table, local_count, local_checksums) do
    name = get_table_field(table, :name)
    local_cs = Map.get(local_checksums, name)
    sender_cs = get_table_field(table, :checksum)

    cond do
      checksums_match?(sender_cs, local_cs) -> true
      checksums_comparable?(sender_cs, local_cs) -> false
      true -> local_count == (get_table_field(table, :row_count) || 0)
    end
  end

  # Safely get a field from a table map (handles both atom and string keys)
  defp get_table_field(table, field) when is_atom(field) do
    Map.get(table, field) || Map.get(table, Atom.to_string(field))
  end

  # Checksum display/comparison helpers — checksums can be strings, :too_large, or nil
  defp format_checksum(nil), do: "—"
  defp format_checksum(:too_large), do: gettext("large")
  defp format_checksum(cs) when is_binary(cs), do: String.slice(cs, 0, 6)
  defp format_checksum(_), do: "—"

  defp checksums_match?(s, l) when is_binary(s) and is_binary(l), do: s == l
  defp checksums_match?(_, _), do: false

  defp checksums_comparable?(s, l), do: is_binary(s) and is_binary(l)

  defp table_differs?(table, local_counts, local_checksums) do
    name = get_table_field(table, :name)
    local_count = Map.get(local_counts, name)

    if is_nil(local_count) do
      true
    else
      table_data_differs?(table, local_count, Map.get(local_checksums, name))
    end
  end

  defp table_data_differs?(table, local_count, local_cs) do
    sender_cs = get_table_field(table, :checksum)

    if sender_cs && local_cs do
      sender_cs != local_cs
    else
      sender_count = get_table_field(table, :row_count) || 0
      local_count != sender_count
    end
  end

  defp build_local_counts_and_checksums(tables) do
    Enum.reduce(tables, {%{}, %{}}, fn t, {counts, checksums} ->
      name = get_table_field(t, :name)

      count =
        case SchemaInspector.get_local_count(name) do
          {:ok, c} -> c
          {:error, _} -> nil
        end

      checksum =
        case SchemaInspector.get_table_checksum(name) do
          {:ok, cs} -> cs
          _ -> nil
        end

      {Map.put(counts, name, count), Map.put(checksums, name, checksum)}
    end)
  end

  defp maybe_notify_remote(%{direction: "sender"} = connection, token) do
    Logger.info(
      "[Sync.Connections] Notifying remote site (async) " <>
        "| uuid=#{connection.uuid} " <>
        "| remote_url=#{connection.site_url}"
    )

    notify_remote_async(fn -> log_remote_notification(connection, token) end)
  end

  defp maybe_notify_remote(_connection, _token), do: :ok

  defp log_remote_notification(connection, token) do
    result = ConnectionNotifier.notify_remote_site(connection, token)

    case result do
      {:ok, r} ->
        Logger.info(
          "[Sync.Connections] Remote notification complete " <>
            "| uuid=#{connection.uuid} " <>
            "| success=#{r.success} " <>
            "| status=#{r.status} " <>
            "| message=#{inspect(r.message)}"
        )
    end
  end

  # Keeps both `:changeset` (for any future `<.translatable_field>` use)
  # and `:form = to_form(changeset, as: :connection)` (for the core
  # `<.input>` / `<.select>` components) in sync. nil changeset clears
  # both assigns — used when exiting edit/new mode.
  defp assign_form(socket, nil) do
    socket
    |> assign(:changeset, nil)
    |> assign(:form, nil)
  end

  defp assign_form(socket, %Ecto.Changeset{} = changeset) do
    socket
    |> assign(:changeset, changeset)
    |> assign(:form, to_form(changeset, as: :connection))
  end

  # Delegate to PhoenixKitSync.AsyncTasks for the actual supervision. The
  # logic + tests live there; this LV just calls the helper.
  defp notify_remote_async(fun), do: PhoenixKitSync.AsyncTasks.notify_remote_async(fun)
end
