defmodule PhoenixKitSync.JsonTest do
  use ExUnit.Case, async: true

  alias PhoenixKitSync.Json

  test "encode/1 answers an error for what JSON cannot carry" do
    assert Json.encode(%{"a" => nil}) == {:ok, ~s({"a":null})}

    for bad <- [<<255>>, {1, 2}, self()] do
      assert {:error, %_{}} = Json.encode(%{"a" => [bad]})
    end
  end

  test "decode/1 answers an error for a number too large to hold" do
    assert Json.decode(~s([1])) == {:ok, [1]}
    assert {:error, _} = Json.decode("{")
    assert Json.decode(String.duplicate("9", 2_000_000)) == {:error, :number_too_large}
  end
end
