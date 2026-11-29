defmodule SuperPiTest do
  use ExUnit.Case, async: true
  doctest SuperPi

  test "greets the world" do
    assert SuperPi.hello() == :world
  end
end
