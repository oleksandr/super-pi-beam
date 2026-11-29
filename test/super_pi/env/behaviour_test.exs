defmodule SuperPi.Env.BehaviourTest do
  use ExUnit.Case, async: true

  alias SuperPi.Env.Behaviour

  @callbacks [
    id: 0,
    read_file: 2,
    write_file: 3,
    edit_file: 4,
    list_files: 2,
    scan_lines: 3,
    exec_command: 3
  ]

  test "declares the seven callbacks of an execution environment" do
    assert Enum.sort(Behaviour.behaviour_info(:callbacks)) == Enum.sort(@callbacks)
    assert Behaviour.behaviour_info(:optional_callbacks) == []
  end

  for impl <- [SuperPi.Env.Local, SuperPi.Env.Shared] do
    test "#{inspect(impl)} declares the behaviour and exports every callback" do
      impl = unquote(impl)
      Code.ensure_loaded!(impl)

      assert Behaviour in (impl.module_info(:attributes)
                           |> Keyword.get_values(:behaviour)
                           |> List.flatten())

      for {name, arity} <- @callbacks do
        assert function_exported?(impl, name, arity), "#{inspect(impl)}.#{name}/#{arity}"
      end
    end
  end

  test "an environment id is a string" do
    assert is_binary(SuperPi.Env.Local.id())
  end
end
