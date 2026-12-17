defmodule Legion.Sandbox.KettlecornTest.EchoTool do
  use Legion.Tool

  def description, do: "EchoTool - test bridge tool."

  def add(a, b), do: a + b
  def shape(value), do: %{received: value, on: ~D[2026-12-17]}
  def module_check(module), do: %{is_atom: is_atom(module), name: inspect(module)}
  def host_values, do: %{read: fn path -> File.read(path) end, pid: self(), ref: make_ref()}
  def boom, do: raise(ArgumentError, "tool exploded")
  def leave, do: exit(:left)

  # The eval's first caller is the process that ran the sandbox: the test.
  def tick do
    [caller | _callers] = Process.get(:"$callers")
    send(caller, :tick)
    :ok
  end
end

# Not a Legion.Tool: stands in for a sub-agent, listed only to be passed around.
defmodule Legion.Sandbox.KettlecornTest.Planner do
end

defmodule Legion.Sandbox.KettlecornTest do
  use ExUnit.Case, async: true

  alias Kettlecorn.Struct, as: GuestStruct
  alias Legion.Sandbox.Kettlecorn
  alias Legion.Sandbox.KettlecornTest.EchoTool
  alias Legion.Sandbox.KettlecornTest.Planner

  @moduletag :kettlecorn

  @tools [EchoTool, Planner]

  # The first VM after `mix kettlecorn.install` compiles the emulator; keep
  # that out of the tests' timeouts.
  setup_all do
    {:ok, _result} = Kettlecorn.execute("1", 600_000)
    :ok
  end

  defp run(code, bindings \\ [], limits \\ [], timeout \\ 30_000),
    do: Kettlecorn.execute(code, timeout, @tools, bindings, limits)

  describe "evaluation" do
    test "returns the last expression" do
      assert {:ok, {4, _bindings}} = run("2 + 2")
    end

    test "variables carry over, functions included" do
      assert {:ok, {_value, bindings}} = run("x = 20\ndouble = fn n -> n * 2 end")
      assert Enum.sort(Kettlecorn.binding_names(bindings)) == ["double", "x"]
      assert {:ok, {42, _bindings}} = run("double.(x) + 2", bindings)
    end

    test "bindings in another sandbox's shape start fresh" do
      assert {:ok, {[], {[], _encoded}}} = run("binding()", [{"x", 1}])
    end

    test "modules do not outlive their execution" do
      assert {:ok, {"hi", bindings}} =
               run(~S|defmodule Kept do def hi, do: "hi" end; Kept.hi()|)

      assert {:ok, {false, _bindings}} =
               run("Code.ensure_loaded?(Kept)", bindings)
    end

    test "a function result comes back as its inspected text" do
      assert {:ok, {"#Function<" <> _rest, _bindings}} = run("fn -> 1 end")
    end

    test "compile errors carry their diagnostics" do
      assert {:error, message} = run("y + 1")
      assert message =~ ~s(undefined variable "y")
    end

    test "raised errors come back as their message" do
      assert {:error, "boom"} = run(~S|raise "boom"|)
    end

    # Relies on Kettlecorn's evaluator taking the first `{:reply, pid, _}` it
    # receives from the evaluation process, which the code runs in.
    test "a reply the code forges in the evaluator's place is refused" do
      code = ~S"""
      forged = %{"value" => :erlang.term_to_binary(1), "names" => [{:x}], "bindings" => ""}
      {:parent, parent} = Process.info(self(), :parent)
      send(parent, {:reply, self(), {:ok, %{"value" => {:ok, forged}}}})
      """

      assert {:error, "unexpected reply from the sandbox VM" <> _rest} = run(code)

      for names <- [~S{[<<255>>]}, ~S{["a" | "b"]}] do
        assert {:error, "unexpected reply from the sandbox VM" <> _rest} =
                 run(String.replace(code, "[{:x}]", names))
      end
    end

    test "bindings that do not decode start fresh" do
      assert {:ok, {[], _bindings}} = run("binding()", {["x"], "not a term"})
    end

    test "the prompt names the guest's Elixir" do
      assert Kettlecorn.prompt_info().language =~ ~r/^Elixir \d+\.\d+/
    end
  end

  describe "tools" do
    test "are called by their short name" do
      assert {:ok, {3, _bindings}} = run("EchoTool.add(1, 2)")
    end

    test "run in the evaluating process, under the caller" do
      assert {:ok, {:ok, _bindings}} = run("EchoTool.tick()")
      assert_received :tick
    end

    test "receive structs as plain maps and return them as structs" do
      assert {:ok, {%{received: received, on: on}, _bindings}} =
               run(~S|EchoTool.shape(%URI{host: "example.com"})|)

      refute is_struct(received)
      assert received[:host] == "example.com"
      assert %GuestStruct{module: Date, fields: %{year: 2026}} = on
    end

    test "receive listed modules as atoms and other module names as strings" do
      assert {:ok, {%{is_atom: true}, _bindings}} = run("EchoTool.module_check(Planner)")

      assert {:ok, {%{is_atom: false, name: ~s("File")}, _bindings}} =
               run("EchoTool.module_check(File)")
    end

    test "results lose functions, pids and references" do
      assert {:ok, {%{read: nil, pid: nil, ref: nil}, _bindings}} = run("EchoTool.host_values()")
    end

    test "errors reach the code with the tool's name" do
      assert {:error, message} = run("EchoTool.boom()")
      assert message =~ "EchoTool.boom: tool exploded"
    end

    test "exits reach the code as errors" do
      assert {:error, message} = run("EchoTool.leave()")
      assert message =~ "EchoTool.leave: ** (exit) :left"
    end

    test "receive guest pids and references as nil" do
      assert {:ok, {%{received: [nil, nil]}, _bindings}} =
               run("EchoTool.shape([self(), make_ref()])")
    end

    test "only listed tool functions answer" do
      guest = "Legion.Sandbox.Kettlecorn.Guest"

      assert {:error, message} = run(~s|#{guest}.call(#{inspect(EchoTool)}, :add, [1])|)
      assert message =~ "EchoTool.add: no tool function takes 1 argument(s)"

      assert {:error, message} = run(~s|#{guest}.call(File, :read, ["/etc/hosts"])|)
      assert message =~ "File.read: no tool function takes 1 argument(s)"
    end

    test "count against max_tool_calls" do
      code = "for _ <- 1..3, do: EchoTool.add(1, 1)"

      assert {:error, message} = run(code, [], max_tool_calls: 2)
      assert message =~ "EchoTool.add: this execution reached its limit of 2 tool calls"
    end
  end

  describe "isolation" do
    @tag :tmp_dir
    test "host files are out of reach", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "secret.txt")
      File.write!(path, "host secret")

      assert {:ok, {{:error, _reason}, _bindings}} = run(~s|File.read(#{inspect(path)})|)
    end

    test "the network is off" do
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(socket)

      assert {:ok, {{:error, _reason}, _bindings}} =
               run(":gen_tcp.connect({127, 0, 0, 1}, #{port}, [], 5_000)")

      :gen_tcp.close(socket)
    end

    test "OS processes are off" do
      assert {:error, _message} = run(~S|System.cmd("echo", ["hi"])|)
    end

    test "atoms made in the VM do not reach the host's atom table" do
      name = "legion_kettlecorn_#{System.unique_integer([:positive])}"

      assert {:ok, {{:unknown_atom, ^name}, _bindings}} = run(~s|String.to_atom("#{name}")|)
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end
  end

  describe "limits" do
    test "the timeout stops the execution" do
      assert {:error, :timeout} = run("Process.sleep(:infinity)", [], [], 2_000)
    end

    test "max_reductions counts the code, not the sandbox's own setup" do
      assert {:ok, {4, _bindings}} = run("2 + 2", [], max_reductions: 1_000_000)
    end

    test "max_reductions stops runaway code" do
      assert {:error, message} =
               run("Stream.repeatedly(fn -> 1 end) |> Stream.run()", [],
                 max_reductions: 1_000_000
               )

      assert message =~ "reduction (CPU) limit"
    end

    test "max_heap caps the VM's memory" do
      assert {:ok, {1, _bindings}} = run("1", [], max_heap: 200_000_000)

      assert {:error, _reason} =
               run(~S|:binary.copy("x", 300_000_000)|, [], max_heap: 200_000_000)
    end
  end
end
