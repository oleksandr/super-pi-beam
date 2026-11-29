defmodule SuperPi.MembershipTest do
  use ExUnit.Case, async: false

  alias SuperPi.Membership
  alias SuperPi.Testing.Membership, as: Fake

  test "the default implementation reads Node.list/0" do
    assert Membership.impl() == SuperPi.Membership.Default
    assert Membership.nodes() == Node.list()
    refute Membership.alive?("nobody@nowhere")
  end

  describe "fake implementation" do
    setup do
      Fake.install!([:a@host, :b@host])
      :ok
    end

    test "reports the nodes the test sets" do
      assert Membership.nodes() == [:a@host, :b@host]
      assert Membership.alive?(:a@host)
      assert Membership.alive?("b@host")
      refute Membership.alive?("c@host")

      Fake.set_nodes([])
      assert Membership.nodes() == []
      refute Membership.alive?("a@host")
    end
  end
end
