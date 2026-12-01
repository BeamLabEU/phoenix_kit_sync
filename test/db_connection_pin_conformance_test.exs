defmodule PhoenixKitSync.DBConnectionPinConformanceTest do
  use ExUnit.Case, async: true

  test "Hex consumers require the patched db_connection and can use later 2.x minors" do
    requirement = Keyword.fetch!(Mix.Project.config()[:deps], :db_connection)

    refute Version.match?("2.10.2", requirement)
    assert Version.match?("2.10.3", requirement)
    assert Version.match?("2.11.0", requirement)
    refute Version.match?("3.0.0", requirement)
  end
end
