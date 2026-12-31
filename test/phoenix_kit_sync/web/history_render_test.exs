defmodule PhoenixKitSync.Web.HistoryRenderTest do
  @moduledoc """
  What the History page draws with core's table, pager and dialog, rendered
  from bare assigns so that no database is needed.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias PhoenixKitSync.Transfer
  alias PhoenixKitSync.Web.History

  @long_name "a_table_with_a_name_long_enough_to_push_the_other_columns_out"

  defp transfer(attrs) do
    struct!(
      %Transfer{
        uuid: UUIDv7.generate(),
        direction: "receive",
        table_name: @long_name,
        status: "completed",
        connection: nil,
        bytes_transferred: 2048,
        inserted_at: ~U[2026-12-30 14:05:09Z]
      },
      attrs
    )
  end

  defp page(overrides) do
    assigns =
      Map.merge(
        %{
          __changed__: nil,
          flash: %{},
          current_locale: "en",
          config: %{enabled: true},
          direction_filter: nil,
          status_filter: nil,
          statuses: ["completed"],
          transfers: [],
          total_count: 0,
          pending_approval_count: 0,
          page: 1,
          total_pages: 1,
          show_approval_modal: false,
          selected_transfer: nil
        },
        overrides
      )

    assigns |> History.render() |> rendered_to_string() |> LazyHTML.from_fragment()
  end

  defp texts(html, selector),
    do: html |> LazyHTML.query(selector) |> Enum.map(&String.trim(LazyHTML.text(&1)))

  # Core's `fit` cuts a lead cell off unless its text is in a `truncate` element.
  test "the lead column truncates a long table name and keeps it in the title" do
    html = page(%{transfers: [transfer([])], total_count: 1})
    lead = LazyHTML.query(html, "#sync-transfers-fit td[data-col-lead] .truncate")

    assert LazyHTML.attribute(lead, "title") == [@long_name]
    assert String.trim(LazyHTML.text(lead)) == @long_name
  end

  test "an empty history says so" do
    assert LazyHTML.text(page(%{})) =~ "No transfers found"
  end

  test "the pager sends the page event" do
    html = page(%{transfers: [transfer([])], total_count: 41, page: 2, total_pages: 3})

    pages =
      html |> LazyHTML.query("button[phx-click=page]") |> LazyHTML.attribute("phx-value-page")

    assert Enum.uniq(pages) |> Enum.sort() == ["1", "2", "3"]
    assert LazyHTML.text(html) =~ "Page 2 of 3"
  end

  test "the dialog of a transfer that waits has its buttons outside the scrolled part" do
    selected = transfer(status: "pending_approval", requires_approval: true)
    html = page(%{show_approval_modal: true, selected_transfer: selected})

    assert texts(html, "dialog#transfer-modal > .modal-box > .modal-action button") ==
             ["Deny", "Approve"]

    assert texts(html, "#transfer-modal-title") |> hd() =~ "Transfer Details"
  end
end
