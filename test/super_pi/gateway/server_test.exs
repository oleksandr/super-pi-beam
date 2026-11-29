defmodule SuperPi.Gateway.ServerTest do
  use SuperPi.DataCase, async: false

  describe "non-loopback bind without a token" do
    test "binding a non-loopback address without a configured token is refused" do
      result =
        try do
          {:built, SuperPi.Gateway.Server.child_spec(ip: {0, 0, 0, 0}, port: 0)}
        rescue
          e -> {:refused, e}
        end

      assert {:refused, _} = result, "child_spec accepted 0.0.0.0 with no authentication token"
    end
  end
end
