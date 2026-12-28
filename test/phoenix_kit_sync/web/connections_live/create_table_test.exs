defmodule PhoenixKitSync.Web.ConnectionsLive.CreateTableTest do
  use PhoenixKitSync.LiveCase

  import ExUnit.CaptureLog

  alias PhoenixKitSync.Connections
  alias PhoenixKitSync.Errors
  alias PhoenixKitSync.SchemaInspector
  alias PhoenixKitSync.Test.Repo, as: TestRepo
  alias PhoenixKitSync.Test.StubRemote

  # Precise Transfer > Create Table builds the local table from the schema
  # the sender's table-schema API returns. That API describes columns as
  # column_name / data_type / is_nullable; newer senders add primary_key.

  @table "ct_remote_only"

  setup %{conn: conn} do
    StubRemote.reset()
    on_exit(&StubRemote.reset/0)

    StubRemote.put_tables([%{"name" => @table, "row_count" => 1, "depends_on" => []}])

    {:ok, connection, _token} =
      Connections.create_connection(%{
        "name" => "Stub sender #{System.unique_integer([:positive])}",
        "direction" => "receiver",
        "status" => "active",
        "site_url" => StubRemote.url()
      })

    {:ok,
     conn: put_test_scope(conn, fake_scope(user_uuid: PhoenixKitSync.TestActor.uuid())),
     connection: connection}
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp wait_for(view, fun, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout

    Stream.repeatedly(fn -> assigns(view) end)
    |> Enum.find(fn assigns ->
      fun.(assigns) or System.monotonic_time(:millisecond) > deadline or
        (Process.sleep(20) && false)
    end)
  end

  defp open_table_details(conn, connection, table \\ @table) do
    {:ok, view, _html} =
      live(conn, "/en/admin/sync/connections?action=sync&id=#{connection.uuid}")

    wait_for(view, &(&1.sync_loading == false))
    render_click(view, "switch_sync_tab", %{"tab" => "details"})
    render_click(view, "select_detail_table", %{"table" => table})
    wait_for(view, &(&1.loading_schema == false))
    view
  end

  defp column(name, type, nullable) do
    %{
      "column_name" => name,
      "data_type" => type,
      "is_nullable" => if(nullable, do: "YES", else: "NO"),
      "column_default" => nil,
      "character_maximum_length" => nil
    }
  end

  test "creates the table, with its primary key, from a sender that sends one", %{
    conn: conn,
    connection: connection
  } do
    StubRemote.put_schema(@table, %{
      "table_name" => @table,
      "columns" => [column("code", "text", false), column("note", "text", true)],
      "primary_key" => ["code"]
    })

    view = open_table_details(conn, connection)
    refute assigns(view).local_table_exists

    # The page reads the normalised shape, whatever the sender sent.
    assert Enum.map(assigns(view).detail_table_schema["columns"], & &1["name"]) == [
             "code",
             "note"
           ]

    render_click(view, "create_detail_table", %{})

    assert SchemaInspector.table_exists?(@table)
    assert {:ok, ["code"]} = SchemaInspector.get_primary_key(@table)
    assert assigns(view).local_table_exists

    # DDL on this site's database: logged under the admin who clicked.
    assert_activity_logged("sync.table.created",
      actor_uuid: assigns(view).phoenix_kit_current_scope.user.uuid,
      metadata_has: %{"table_name" => @table}
    )
  end

  test "an older sender's schema without primary_key is refused, saying why", %{
    conn: conn,
    connection: connection
  } do
    # Created without a key, the table could never be pulled into.
    StubRemote.put_schema(@table, %{
      "table_name" => @table,
      "columns" => [column("code", "text", false)]
    })

    view = open_table_details(conn, connection)
    render_click(view, "create_detail_table", %{})

    assert has_element?(view, "#flash-error", Errors.message(:schema_without_primary_key))
    refute SchemaInspector.table_exists?(@table)
  end

  test "a refused schema shows the translated reason", %{conn: conn, connection: connection} do
    StubRemote.put_schema(@table, %{
      "table_name" => @table,
      "columns" => [column("code", "text UNIQUE", false)],
      "primary_key" => ["code"]
    })

    view = open_table_details(conn, connection)
    html = render_click(view, "create_detail_table", %{})

    assert has_element?(view, "#flash-error", Errors.message(:invalid_column_type))
    refute html =~ ":invalid_column_type"
    refute SchemaInspector.table_exists?(@table)
  end

  test "a database refusal shows the database's message and is logged", %{
    conn: conn,
    connection: connection
  } do
    # A view takes the name without being a table this site lists.
    TestRepo.query!(~s[CREATE VIEW "#{@table}" AS SELECT 1 AS code])

    StubRemote.put_schema(@table, %{
      "table_name" => @table,
      "columns" => [column("code", "text", false)],
      "primary_key" => ["code"]
    })

    view = open_table_details(conn, connection)

    {html, log} =
      with_log(fn -> render_click(view, "create_detail_table", %{}) end)

    assert html =~ "already exists"
    refute html =~ "Postgrex"
    assert log =~ "Create table #{inspect(@table)} failed"
  end

  test "a table name with a line break cannot start a line of its own in the log", %{
    conn: conn,
    connection: connection
  } do
    name = "ct_forged\nforged entry"
    StubRemote.put_tables([%{"name" => name, "row_count" => 1, "depends_on" => []}])

    StubRemote.put_schema(name, %{
      "table_name" => name,
      "columns" => [column("code", "text", false)],
      "primary_key" => ["code"]
    })

    view = open_table_details(conn, connection, name)
    {_html, log} = with_log(fn -> render_click(view, "create_detail_table", %{}) end)

    assert log =~ "Create table #{inspect(name)} failed"
    refute log =~ "\nforged entry"
  end
end
