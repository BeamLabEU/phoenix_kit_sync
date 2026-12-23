defmodule PhoenixKitSync.JsonEncodersTest do
  @moduledoc """
  What the sync protocol and Postgrex encode is encoded by the host's JSON
  library, which is Jason unless the host says otherwise.
  """
  use ExUnit.Case, async: true

  alias PhoenixKitSync.ColumnInfo
  alias PhoenixKitSync.JsonElement
  alias PhoenixKitSync.TableSchema

  @libraries [JSON, Jason]

  test "a list element is written as the list itself" do
    for library <- @libraries do
      assert library.encode!([%JsonElement{value: [1, %{"a" => nil}]}]) == ~s([[1,{"a":null}]])
    end
  end

  test "a table schema goes out whole with either library" do
    schema = %TableSchema{
      table: "t",
      schema: "public",
      columns: [%ColumnInfo{name: "id", type: "uuid"}]
    }

    for library <- @libraries do
      assert %{"table" => "t", "columns" => [%{"name" => "id", "type" => "uuid"}]} =
               schema |> library.encode!() |> JSON.decode!()
    end
  end
end
