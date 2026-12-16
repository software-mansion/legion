defmodule Legion.Sandbox.LuaTest.EchoTool do
  use Legion.Tool

  def description, do: "EchoTool - test bridge tool."

  def add(a, b), do: a + b
  def add(a, b, c), do: a + b + c
  def shape(value), do: %{received: value, tag: :ok}
  def module_check(module), do: %{is_atom: is_atom(module), name: inspect(module)}
  def pair, do: {:ok, 42}
  def host_fun, do: %{name: "reader", read: fn path -> {:host_called, path} end}
  def boom, do: raise(ArgumentError, "tool exploded")
  def throw_it, do: throw(:tool_escaped)
  def exit_it, do: exit(:tool_exited)
end

defmodule Legion.Sandbox.LuaTest.ListStruct do
  defstruct [:id, :name]
end

defmodule Legion.Sandbox.LuaTest.ListTool do
  use Legion.Tool

  alias Legion.Sandbox.LuaTest.ListStruct

  def description, do: "ListTool - test bridge tool."

  def get_list(num_elements) do
    for id <- 1..num_elements, do: %ListStruct{id: id, name: "#{id}"}
  end
end

defmodule Legion.Sandbox.LuaTest.CountTool do
  use Legion.Tool

  def description, do: "CountTool - test bridge tool."

  # The eval's first caller is the process that ran the sandbox: the test.
  def tick do
    [caller | _callers] = Process.get(:"$callers")
    send(caller, :tick)
    :ok
  end
end

# NOT a Legion.Tool - stands in for a sub-agent module that only reaches the
# sandbox via AgentTool.extra_allowed_modules/0, where it is meant to be a bare
# module *reference* for `AgentTool.call(FakeSubAgent, task)`, never a callable.
defmodule Legion.Sandbox.LuaTest.FakeSubAgent do
  def internal_capability(marker), do: {:reached_host, marker}
end

defmodule Legion.Sandbox.LuaTest do
  use ExUnit.Case, async: true

  doctest Legion.Sandbox.Lua, import: true

  alias Legion.Sandbox.Lua
  alias Legion.Sandbox.LuaTest.CountTool
  alias Legion.Sandbox.LuaTest.EchoTool
  alias Legion.Sandbox.LuaTest.FakeSubAgent
  alias Legion.Sandbox.LuaTest.ListTool
  alias Legion.Test.Support.MathAgent

  test "multiple return values become a list" do
    assert {:ok, {[1, 2], _}} = Lua.execute("return 1, 2", 15_000)
  end

  test "local variables do not persist, globals do" do
    {:ok, {nil, bindings}} = Lua.execute("local a = 1\nb = 2", 15_000)
    assert {:ok, {nil, _}} = Lua.execute("return a", 15_000, [], bindings)
    assert {:ok, {2, _}} = Lua.execute("return b", 15_000, [], bindings)
  end

  test "global keys that are not UTF-8 strings are not carried as bindings" do
    code = "_G[7] = 1\n_G[2.5] = 1\n_G[true] = 1\n_G[\"\\255\"] = 1\nb = 2"

    {:ok, {nil, bindings}} = Lua.execute(code, 15_000)
    assert bindings == [{"b", 2}]
    assert {:ok, {2, _}} = Lua.execute("return b", 15_000, [], bindings)
  end

  test "stored bindings with names restore cannot set are skipped" do
    bindings = [{7, 1}, {<<255>>, 1}, {"b", 2}]
    assert {:ok, {2, _}} = Lua.execute("return b", 15_000, [], bindings)
  end

  test "bindings survive the term round-trip a store does" do
    {:ok, {nil, bindings}} = Lua.execute("count = EchoTool.add(1, 2)", 15_000, [EchoTool])

    revived = bindings |> :erlang.term_to_binary() |> :erlang.binary_to_term()

    assert {:ok, {3, _}} = Lua.execute("return count", 15_000, [EchoTool], revived)

    assert {:ok, {4, _}} =
             Lua.execute("return EchoTool.add(count, 1)", 15_000, [EchoTool], revived)

    assert Lua.binding_names(revived) == ["count"]
  end

  test "bindings are plain data: functions, cycles, and dead tables are not carried" do
    code = """
    count = 1
    flag = false
    items = {1, {x = 2}}
    cyclic = {}
    cyclic.self = cyclic
    local dead = {1, 2, 3}
    function helper() return 1 end
    saved = EchoTool.add
    """

    {:ok, {nil, bindings}} = Lua.execute(code, 15_000, [EchoTool])

    assert Enum.sort(bindings) ==
             [{"count", 1}, {"cyclic", []}, {"flag", false}, {"items", [1, %{"x" => 2}]}]

    assert {:ok, {2, _}} = Lua.execute("return items[2].x", 15_000, [EchoTool], bindings)
  end

  test "rebinding _G does not affect which globals are exported" do
    assert {:ok, {nil, [{"x", 1}]}} = Lua.execute("_G = nil\nx = 1", 15_000)
    assert {:ok, {nil, [{"y", 2}]}} = Lua.execute("_G = {evil = 1}\ny = 2", 15_000)
  end

  test "a stored tool reference resolves against the tools of the run that reads it" do
    {:ok, {nil, bindings}} = Lua.execute("planner = EchoTool", 15_000, [EchoTool])

    assert {:ok, {%{"is_atom" => true}, _}} =
             Lua.execute("return EchoTool.module_check(planner)", 15_000, [EchoTool], bindings)
  end

  test "a global named after a tool is neither exported nor restored over the tool" do
    assert {:ok, {nil, []}} = Lua.execute("EchoTool = 1", 15_000, [EchoTool])

    assert {:ok, {3, _}} =
             Lua.execute("return EchoTool.add(1, 2)", 15_000, [EchoTool], [{"EchoTool", 1}])
  end

  test "parse errors come back as errors" do
    assert {:error, message} = Lua.execute("local x =;", 15_000)
    assert message =~ "Failed to compile Lua!"
  end

  test "parsing runs under the eval's limits, not in check/2" do
    nested = "return " <> String.duplicate("{", 30_000) <> String.duplicate("}", 30_000)

    assert Lua.check(nested, []) == :ok
    assert {:error, :timeout} = Lua.execute(nested, 100)
  end

  test "code the parser crashes on is an error" do
    assert {:error, message} = Lua.execute("goto --c", 15_000)
    assert is_binary(message)
  end

  test "bare-expression mistake gets a return hint" do
    assert {:error, message} = Lua.execute("x = 1\nx", 15_000)
    assert message =~ "return <expression>"
  end

  test "tool tables passed as arguments resolve to their module atom" do
    assert {:ok, {value, _}} =
             Lua.execute("return EchoTool.module_check(EchoTool)", 15_000, [EchoTool])

    assert value == %{"is_atom" => true, "name" => "Legion.Sandbox.LuaTest.EchoTool"}
  end

  test "runtime errors are returned as error strings" do
    assert {:error, message} = Lua.execute("error('boom')", 15_000)
    assert message =~ "boom"
  end

  test "host escapes are sandboxed" do
    for code <- [
          "os.getenv('HOME')",
          "os.execute('ls')",
          "os.exit(1)",
          "io.open('/etc/hosts')",
          "print('hi')",
          "require('os')",
          "load('return 1')",
          "dofile('/etc/hosts')",
          "debug(1)"
        ] do
      assert {:error, message} = Lua.execute(code, 15_000)
      assert message =~ "is sandboxed", code
    end

    for code <- ["return debug.setmetatable", "return file.open"] do
      assert {:error, message} = Lua.execute(code, 15_000)
      assert message =~ "attempt to index a function value", code
    end
  end

  test "an oversized string is refused by the VM instead of racing the heap kill" do
    # 6 MB exceeds the 5 MB string ceiling derived from max_heap, yet stays
    # under the 10 MB binary budget - only the VM ceiling can catch it.
    assert {:error, message} =
             Lua.execute("return string.rep('x', 6000000)", 15_000, [], [], max_heap: 10_000_000)

    assert message =~ "resulting string too large"
  end

  test "tool functions are callable with arity dispatch" do
    assert {:ok, {3, _}} = Lua.execute("return EchoTool.add(1, 2)", 15_000, [EchoTool])
    assert {:ok, {6, _}} = Lua.execute("return EchoTool.add(1, 2, 3)", 15_000, [EchoTool])
  end

  test "wrong tool arity returns a helpful error" do
    assert {:error, message} = Lua.execute("return EchoTool.add(1)", 15_000, [EchoTool])
    assert message =~ "EchoTool.add takes 2 or 3 argument(s), got 1"
  end

  test "lua tables arrive as maps or lists, results convert back" do
    assert {:ok, {value, _}} =
             Lua.execute("return EchoTool.shape({name = 'ada', tags = {1, 2}})", 15_000, [
               EchoTool
             ])

    assert value == %{"received" => %{"name" => "ada", "tags" => [1, 2]}, "tag" => "ok"}
  end

  test "a long list of structs from a tool keeps its order through ipairs and back" do
    code = """
    talks=ListTool.get_list(40)
    list={}
    for _,t in ipairs(talks) do table.insert(list, t.id) end
    return list
    """

    assert {:ok, {list, _}} = Lua.execute(code, 15_000, [ListTool])
    assert list == Enum.to_list(1..40)
  end

  test "tuple results become arrays" do
    assert {:ok, {["ok", 42], _}} = Lua.execute("return EchoTool.pair()", 15_000, [EchoTool])
  end

  test "elixir functions in tool results and bindings are dropped, not bridged" do
    assert {:ok, {%{"name" => "reader"}, _}} =
             Lua.execute("return EchoTool.host_fun()", 15_000, [EchoTool])

    assert {:error, message} =
             Lua.execute("return EchoTool.host_fun().read('/etc/hosts')", 15_000, [EchoTool])

    assert message =~ "attempt to call a nil value"

    assert {:ok, {nil, _}} = Lua.execute("return p", 15_000, [], [{"p", fn _ -> :host end}])
  end

  test "tool exceptions surface with the tool name" do
    assert {:error, message} = Lua.execute("EchoTool.boom()", 15_000, [EchoTool])
    assert message =~ "EchoTool.boom"
    assert message =~ "tool exploded"
  end

  test "tool throws and exits are caught, matching the Elixir sandbox" do
    assert {:error, {:throw, :tool_escaped}} =
             Lua.execute("EchoTool.throw_it()", 15_000, [EchoTool])

    assert {:error, {:exit, :tool_exited}} =
             Lua.execute("EchoTool.exit_it()", 15_000, [EchoTool])
  end

  test "non-tool modules are reference-only: no functions bridged into Lua" do
    # The executor passes `tools ++ extra_allowed_modules` as one list; a
    # sub-agent module in that list is meant as a bare module reference for
    # `AgentTool.call(FakeSubAgent, task)`, never a callable. Only modules
    # built with `use Legion.Tool` get their functions bridged.
    assert {:error, message} =
             Lua.execute(
               "return FakeSubAgent.internal_capability('from_lua')",
               15_000,
               [FakeSubAgent]
             )

    assert message =~ "attempt to call a nil value"

    assert {:ok, {value, _}} =
             Lua.execute("return EchoTool.module_check(FakeSubAgent)", 15_000, [
               EchoTool,
               FakeSubAgent
             ])

    assert value == %{"is_atom" => true, "name" => "Legion.Sandbox.LuaTest.FakeSubAgent"}
  end

  test "non-Elixir modules in the tools list are left out instead of crashing" do
    # `extra_allowed_modules/0` may list Erlang modules for the Elixir
    # sandbox; they have no short name to register a Lua table under.
    assert {:ok, {3, _}} =
             Lua.execute("return EchoTool.add(1, 2)", 15_000, [:erlang, EchoTool, :math])

    assert {:ok, {nil, _}} = Lua.execute("return erlang", 15_000, [:erlang])
  end

  test "meta functions from Legion.Tool are not bridged" do
    assert {:error, message} = Lua.execute("return EchoTool.description()", 15_000, [EchoTool])
    assert message =~ "attempt to call a nil value"
  end

  test "timeout kills the evaluation" do
    assert {:error, :timeout} = Lua.execute("while true do end", 100)
  end

  test "reduction budget kills a busy loop" do
    assert {:error, message} =
             Lua.execute("local n = 0\nfor i = 1, 100000000 do n = n + 1 end", 60_000, [], [],
               max_reductions: 1_000_000
             )

    assert message =~ "reduction (CPU) limit"
  end

  describe "max_tool_calls" do
    test "stops a busy loop of tool calls at 1_000, the default" do
      assert {:error, message} =
               Lua.execute("while true do CountTool.tick() end", 15_000, [CountTool])

      assert message =~
               "CountTool.tick: this execution reached its limit of 1000 tool calls; narrow the " <>
                 "query, pass a list to a function that takes one, or split the work across executions"

      assert ticks() == 1_000
    end

    test "lets exactly that many calls reach the tool, and refuses every one after" do
      code = """
      for i = 1, 3 do CountTool.tick() end
      local refused = 0
      for i = 1, 5 do
        if not pcall(CountTool.tick) then refused = refused + 1 end
      end
      return refused
      """

      assert {:ok, {5, _bindings}} = Lua.execute(code, 15_000, [CountTool], [], max_tool_calls: 3)
      assert ticks() == 3
    end

    test "counts each execution's calls on their own" do
      for _execution <- 1..2 do
        assert {:ok, _result} =
                 Lua.execute("CountTool.tick() CountTool.tick()", 15_000, [CountTool], [],
                   max_tool_calls: 2
                 )
      end

      assert ticks() == 4
    end

    test ":infinity disables it" do
      code = "for i = 1, 1500 do CountTool.tick() end"

      assert {:ok, _result} =
               Lua.execute(code, 15_000, [CountTool], [], max_tool_calls: :infinity)

      assert ticks() == 1_500
    end

    test "is the agent's sandbox_max_tool_calls" do
      {:ok, agent} = Legion.start_link(MathAgent, sandbox_max_tool_calls: 1)

      assert {:error, text} =
               Legion.eval(agent, "MathTool.random_add(1, 2)\nreturn MathTool.random_add(1, 2)")

      assert text =~ "MathTool.random_add: this execution reached its limit of 1 tool calls"
    end
  end

  defp ticks(count \\ 0) do
    receive do
      :tick -> ticks(count + 1)
    after
      0 -> count
    end
  end
end
