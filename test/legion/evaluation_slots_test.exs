defmodule Legion.EvaluationSlotsTest.LatchTool do
  @moduledoc "Holds its evaluation until the test lets go."
  use Legion.Tool

  alias Legion.Sandbox.Lua

  def hold(name) do
    send(:evaluation_slots_test, {:holding, name, self()})

    receive do
      :let_go -> name
      :die -> Process.exit(self(), :kill)
    end
  end

  def vault_principal, do: Vault.get(:principal)

  def evaluate(code) do
    case Lua.execute(code, 1_000) do
      {:ok, {value, _bindings}} -> value
      {:error, error} -> error
    end
  end
end

defmodule Legion.EvaluationSlotsTest do
  # Starts the globally named slot server, which every evaluation on the node
  # goes through while it runs.
  use ExUnit.Case, async: false
  use Mimic

  alias Legion.EvaluationSlots
  alias Legion.EvaluationSlotsTest.LatchTool
  alias Legion.Sandbox.{Lua, Runner}
  alias Legion.Test.Support.{Env, LLMStub}
  alias Legion.Tools.AgentTool

  defmodule LatchAgent do
    @moduledoc "Agent whose code holds its evaluation until the test lets go."
    use Legion.Agent

    def tools, do: [LatchTool]
  end

  defmodule OwnerAgent do
    @moduledoc "Agent that delegates to a sub-agent."
    use Legion.Agent

    def tools, do: [AgentTool]
    def tool_config(AgentTool), do: [agents: [LatchAgent]]
  end

  @moduletag capture_log: true

  setup do
    Process.register(self(), :evaluation_slots_test)
    :ok
  end

  describe "max_concurrent_evaluations" do
    test "an evaluation past the cap waits, and runs once a slot frees up" do
      start_slots(max_concurrent_evaluations: 2)
      first = hold("first")
      first_eval = held("first")
      second = hold("second")
      second_eval = held("second")

      third = hold("third")
      await_waiting(1)
      refute_received {:holding, "third", _eval}

      let_go(first_eval)
      assert Task.await(first) == {:ok, {"first", []}}
      third_eval = held("third")

      let_go(second_eval)
      let_go(third_eval)
      assert Task.await(second) == {:ok, {"second", []}}
      assert Task.await(third) == {:ok, {"third", []}}
      assert %{taken: 0, holders: holders, slots: slots} = :sys.get_state(EvaluationSlots)
      assert holders == %{} and slots == %{}
    end

    test "an evaluation that gets no slot within its timeout fails without running" do
      start_slots(max_concurrent_evaluations: 1)
      first = hold("first")
      first_eval = held("first")

      assert {:error, error} = Lua.execute("return LatchTool.hold('late')", 50, [LatchTool])

      assert error ==
               "evaluation timed out after 50 ms waiting for a free evaluation slot; " <>
                 "the code did not run, so try again"

      assert Runner.error_kind(error) == :timeout
      refute_received {:holding, "late", _eval}
      assert %{waiting: []} = :sys.get_state(EvaluationSlots)

      let_go(first_eval)
      assert Task.await(first) == {:ok, {"first", []}}
    end

    test "a slot granted once the timeout ran out does not run the code" do
      server = start_slots(max_concurrent_evaluations: 1)
      test = self()
      # Leaves the request in the server's mailbox past its timeout.
      :sys.suspend(server)
      waiter = Task.async(fn -> EvaluationSlots.run(20, &send(test, {:ran, &1})) end)
      await_queued(server)
      Process.sleep(50)
      :sys.resume(server)

      assert Task.await(waiter) == :timeout
      refute_received {:ran, _budget}
      assert %{taken: 0, holders: holders} = :sys.get_state(server)
      assert holders == %{}
    end

    test "an evaluation waiting when the server goes down fails without running" do
      server = start_slots(max_concurrent_evaluations: 1)
      first = hold("first")
      first_eval = held("first")
      late = hold("late")
      await_waiting(1)

      Process.exit(server, :kill)

      assert {:error, error} = Task.await(late)
      assert error =~ "the code did not run, so try again"
      refute_received {:holding, "late", _eval}

      let_go(first_eval)
      assert Task.await(first) == {:ok, {"first", []}}
    end

    test "waiting counts against the timeout: the evaluation gets what is left of it" do
      start_slots(max_concurrent_evaluations: 1)
      first = hold("first")
      first_eval = held("first")

      waiter = Task.async(fn -> EvaluationSlots.run(10_000, & &1) end)
      await_waiting(1)
      # Lets time pass while the waiter is queued, so what is left is less.
      Process.sleep(5)
      let_go(first_eval)

      assert Task.await(waiter) <= 9_995
      assert Task.await(first) == {:ok, {"first", []}}
    end

    test "an evaluation killed at its timeout frees its slot" do
      start_slots(max_concurrent_evaluations: 1)

      assert {:error, :timeout} = Lua.execute("return LatchTool.hold('stuck')", 500, [LatchTool])
      held("stuck")
      assert %{taken: 0} = :sys.get_state(EvaluationSlots)

      assert {:ok, {2, []}} = Lua.execute("return 1 + 1", 1_000)
    end

    test "an evaluation killed mid-run frees its slot for the next in line" do
      start_slots(max_concurrent_evaluations: 1)
      doomed = hold("doomed")
      doomed_eval = held("doomed")
      next = hold("next")
      await_waiting(1)

      send(doomed_eval, :die)
      assert {:error, _killed} = Task.await(doomed)

      next_eval = held("next")
      let_go(next_eval)
      assert Task.await(next) == {:ok, {"next", []}}
    end

    test "a caller that dies holding a slot or waiting for one leaves it to the next" do
      start_slots(max_concurrent_evaluations: 1)
      holder = spawn(fn -> Lua.execute("return LatchTool.hold('orphan')", 5_000, [LatchTool]) end)
      held("orphan")
      waiter = spawn(fn -> Lua.execute("return LatchTool.hold('gone')", 5_000, [LatchTool]) end)
      await_waiting(1)
      next = hold("next")
      await_waiting(2)

      Process.exit(waiter, :kill)
      await_waiting(1)
      Process.exit(holder, :kill)

      next_eval = held("next")
      let_go(next_eval)
      assert Task.await(next) == {:ok, {"next", []}}
      refute_received {:holding, "gone", _eval}
    end

    test "defaults to one slot per scheduler and half of them per principal" do
      start_slots([])
      limit = System.schedulers_online()

      assert %{limit: ^limit, limit_per_principal: limit_per_principal} =
               :sys.get_state(EvaluationSlots)

      assert limit_per_principal == max(div(limit, 2), 1)
    end

    test "reads the application config" do
      Env.put_env(:legion, :max_concurrent_evaluations, 3)
      start_slots([])

      assert %{limit: 3, limit_per_principal: 1} = :sys.get_state(EvaluationSlots)
    end

    test "refuses a cap that is not a positive integer" do
      for options <- [
            [max_concurrent_evaluations: 0],
            [max_evaluations_per_principal: :infinity]
          ] do
        assert {:error, reason} = start_supervised({EvaluationSlots, options})
        assert inspect(reason) =~ "to be a positive integer"
      end
    end
  end

  describe "max_evaluations_per_principal" do
    test "a principal at its own cap waits without holding up another principal" do
      start_slots(max_concurrent_evaluations: 2, max_evaluations_per_principal: 1)
      {:ok, first_mallory} = Legion.start_link(LatchAgent, principal: "mallory")
      {:ok, second_mallory} = Legion.start_link(LatchAgent, principal: "mallory")
      {:ok, ada} = Legion.start_link(LatchAgent, principal: "ada")

      first = eval_async(first_mallory, "first mallory")
      first_eval = held("first mallory")
      second = eval_async(second_mallory, "second mallory")
      await_waiting(1)

      ada_task = eval_async(ada, "ada")
      ada_eval = held("ada")
      refute_received {:holding, "second mallory", _eval}

      let_go(first_eval)
      assert {:ok, _text} = Task.await(first)
      second_eval = held("second mallory")

      let_go(second_eval)
      let_go(ada_eval)
      assert {:ok, _text} = Task.await(second)
      assert {:ok, _text} = Task.await(ada_task)
    end

    test "sub-agents inherit their parent's principal" do
      {:ok, owner} = Legion.start_link(OwnerAgent, principal: "mallory")

      assert {:ok, _text} = Legion.eval(owner, "child = AgentTool.start_link(LatchAgent)[2]")

      [child_id] = AgentTool.running(Legion.get_agent_id(owner))
      {:ok, child} = Legion.lookup(child_id)
      assert :sys.get_state(child).config.principal == "mallory"
    end

    test "leaves an application's own :principal vault key to its tools" do
      start_slots(max_concurrent_evaluations: 2)

      {:ok, agent} =
        Legion.start_link(LatchAgent, principal: "mallory", vault: [principal: "from start"])

      assert {:ok, text} = Legion.eval(agent, "return LatchTool.vault_principal()")
      assert text =~ "from start"

      task =
        Task.async(fn ->
          Legion.eval(agent, "return LatchTool.vault_principal(), LatchTool.hold('call')",
            vault: [principal: "from call"]
          )
        end)

      call_eval = held("call")
      assert [%{principal: "mallory"}] = Map.values(:sys.get_state(EvaluationSlots).slots)

      let_go(call_eval)
      assert {:ok, text} = Task.await(task)
      assert text =~ "from call"
    end
  end

  describe "sharing a slot" do
    test "a sub-agent's evaluation runs on the slot of the parent evaluation waiting on it" do
      start_slots(max_concurrent_evaluations: 1)
      script_llm([LLMStub.eval("return LatchTool.hold('child')"), LLMStub.return("done")])
      {:ok, owner} = Legion.start_link(OwnerAgent)

      parent = Task.async(fn -> Legion.eval(owner, "return AgentTool.call(LatchAgent, 'go')") end)
      child_eval = held("child")

      assert %{taken: 1, slots: slots} = :sys.get_state(EvaluationSlots)
      assert [%{evaluations: 2}] = Map.values(slots)

      let_go(child_eval)
      assert {:ok, text} = Task.await(parent)
      assert text =~ "done"
    end

    test "code a tool evaluates runs on the slot of the evaluation that called the tool" do
      start_slots(max_concurrent_evaluations: 1)

      assert {:ok, {2, []}} =
               Lua.execute("return LatchTool.evaluate('return 1 + 1')", 5_000, [LatchTool])
    end

    test "an evaluation whose caller descends from a waiting one joins it once that one gets a slot" do
      start_slots(max_concurrent_evaluations: 1)
      blocker = hold("blocker")
      blocker_eval = held("blocker")
      parent = hold("parent")
      await_waiting(1)

      test = self()

      child =
        Task.async(fn ->
          Process.put(:"$callers", [parent.pid, test])
          Lua.execute("return LatchTool.hold('child')", 5_000, [LatchTool])
        end)

      await_waiting(2)
      let_go(blocker_eval)
      assert Task.await(blocker) == {:ok, {"blocker", []}}

      parent_eval = held("parent")
      child_eval = held("child")
      assert %{taken: 1, waiting: []} = :sys.get_state(EvaluationSlots)

      let_go(parent_eval)
      assert Task.await(parent) == {:ok, {"parent", []}}
      assert %{taken: 1} = :sys.get_state(EvaluationSlots)

      let_go(child_eval)
      assert Task.await(child) == {:ok, {"child", []}}
      assert %{taken: 0} = :sys.get_state(EvaluationSlots)
    end
  end

  defp start_slots(options), do: start_supervised!({EvaluationSlots, options})

  # Unlike `LLMStub.reply_with/1`, emits no ReqLLM telemetry, whose first
  # model lookup can take seconds.
  defp script_llm(objects) do
    {:ok, script} = Agent.start_link(fn -> objects end)

    stub(ReqLLM, :generate_object, fn _model, _messages, _schema, _opts ->
      object = Agent.get_and_update(script, fn [next | rest] -> {next, rest} end)
      {:ok, LLMStub.response(object)}
    end)
  end

  defp hold(name) do
    Task.async(fn -> Lua.execute("return LatchTool.hold('#{name}')", 5_000, [LatchTool]) end)
  end

  defp eval_async(agent, name) do
    Task.async(fn -> Legion.eval(agent, "return LatchTool.hold('#{name}')") end)
  end

  defp held(name) do
    assert_receive {:holding, ^name, eval}, 10_000
    eval
  end

  defp let_go(eval), do: send(eval, :let_go)

  defp await_waiting(count) do
    unless length(:sys.get_state(EvaluationSlots).waiting) == count, do: await_waiting(count)
  end

  defp await_queued(server) do
    unless Process.info(server, :message_queue_len) == {:message_queue_len, 1},
      do: await_queued(server)
  end
end
