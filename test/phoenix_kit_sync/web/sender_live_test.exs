defmodule PhoenixKitSync.Web.SenderLiveTest do
  use PhoenixKitSync.LiveCase

  import ExUnit.CaptureLog

  describe "mount and render" do
    test "renders the initial generate-code form", %{conn: conn} do
      conn = put_test_scope(conn, fake_scope())
      {:ok, _view, html} = live(conn, "/en/admin/sync/send")

      # The Sender LV starts in the :generate_code step. Render shows
      # the page title and the generate button.
      assert html =~ "Send Data" or html =~ "Generate"
    end
  end

  describe "connection code" do
    # An inline `onclick` is blocked by a nonce Content-Security-Policy: the button names
    # the copy with core's `data-pk-copy` and core's listener (phoenix_kit.js) does it.
    test "the copy button carries the code in data-pk-copy, with no inline handler",
         %{conn: conn} do
      conn = put_test_scope(conn, fake_scope())
      {:ok, view, _html} = live(conn, "/en/admin/sync/send")

      html = render_click(view, "generate_code")

      assert [_, code] =
               Regex.run(~r/<button[^>]*id="copy-code-btn"[^>]*data-pk-copy="([^"]+)"/, html)

      assert html =~ ~r/<code[^>]*>\s*#{Regex.escape(code)}\s*<\/code>/
      refute html =~ "onclick"
      refute html =~ "navigator.clipboard"
    end
  end

  describe "a refused code" do
    for event <- ["generate_code", "regenerate_code"] do
      test "#{event}: the next successful try clears the error", %{conn: conn} do
        view = sender(conn)
        {html, _log} = refuse(view, "generate_code")
        assert html =~ "Failed to generate code"

        # "New Code" is not on the start screen, so its event is sent directly.
        refute render_click(view, unquote(event)) =~ "Failed to generate code"
      end

      test "#{event}: says so in words and logs the reason", %{conn: conn} do
        {html, log} = refused(conn, unquote(event))

        assert html =~ "Failed to generate code. Please try again."
        refute html =~ "already_exists"
        assert log =~ "reason=:already_exists"
      end
    end

    # "New Code" deletes the old session first (it is how a code is revoked),
    # so a refusal must not leave that dead code on the screen.
    test "regenerate_code: the revoked code leaves the screen", %{conn: conn} do
      view = sender(conn)
      html = render_click(view, "generate_code")
      [_, code] = Regex.run(~r/data-pk-copy="([^"]+)"/, html)

      {html, _log} = refuse(view, "regenerate_code")

      refute html =~ code
      assert html =~ "Generate Connection Code"
      # Deleted first: the refusal of the new one does not keep the old alive.
      assert PhoenixKitSync.get_session(code) == {:error, :not_found}
    end

    test "a late disconnect after Cancel leaves the page on its start", %{conn: conn} do
      view = sender(conn)
      render_click(view, "generate_code")
      render_click(view, "cancel")

      send(view.pid, {:sync, {:receiver_disconnected, self()}})

      assert render(view) =~ "Generate Connection Code"
    end
  end

  describe "PID → UUIDv7 token refactor pinning (PR #1 fix)" do
    # The fix: `string_to_pid/1` and `pid_to_string/1` were deleted; the
    # disconnect button now carries `phx-value-token` keyed to a stable
    # `UUIDv7.generate()` token stored inside `receiver_data`.
    test "string_to_pid / pid_to_string are no longer defined on Sender" do
      refute function_exported?(PhoenixKitSync.Web.Sender, :string_to_pid, 1)
      refute function_exported?(PhoenixKitSync.Web.Sender, :pid_to_string, 1)
    end
  end

  # Runs `event` against a session store that refuses. A real refusal needs two
  # equal random codes, so the store's module is swapped for the length of the
  # click and the compiled one loaded back. The swap is global: this file must
  # stay `async: false`, and under `--cover` `SessionStore` drops out of the
  # report altogether.
  defp refused(conn, event) do
    view = sender(conn)
    # "regenerate_code" is pressed on a page that already shows a code.
    if event == "regenerate_code", do: render_click(view, "generate_code")

    refuse(view, event)
  end

  defp sender(conn) do
    conn = put_test_scope(conn, fake_scope())
    {:ok, view, _html} = live(conn, "/en/admin/sync/send")
    view
  end

  defp refuse(view, event) do
    module = PhoenixKitSync.SessionStore
    # The store has handled its casts before the stub, which handles none, is in.
    :sys.get_state(module)
    {^module, beam, file} = :code.get_object_code(module)
    conflicts = Code.get_compiler_option(:ignore_module_conflict)

    restore = fn ->
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, file, beam)
      Code.put_compiler_option(:ignore_module_conflict, conflicts)
    end

    on_exit(restore)
    Code.put_compiler_option(:ignore_module_conflict, true)

    Module.create(
      module,
      quote do
        def create(_session), do: {:error, :already_exists}

        def delete(code) do
          :ets.delete(:phoenix_kit_sync_sessions, code)
          :ok
        end
      end,
      Macro.Env.location(__ENV__)
    )

    result = with_log(fn -> render_click(view, event) end)
    restore.()
    result
  end
end
