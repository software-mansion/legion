defmodule Legion.EvaluationSlots do
  @moduledoc """
  Caps how many evaluations of generated code run at once on the node.

  Unlike `Legion.RateLimiter`, which counts per identity and time window, it
  bounds how many evaluations run at the same moment. `Legion` starts it,
  and `Legion.Sandbox.Runner.run/3` takes a slot before it spawns the
  evaluating process and frees it when the evaluation ends, however it ends,
  a crash or the caller's exit included. An evaluation that waits on its tools holds its slot,
  and a Lua evaluation makes one tool call at a time, so the cap also bounds
  the tool calls in flight, database queries among them, and the memory
  evaluations hold. A question pending in `Legion.Tools.HumanTool` holds one
  too, until the human answers or the wait times out.

  Without `Legion` in the supervision tree, as in a test that runs a sandbox
  directly, evaluations take no slot and nothing caps them.

  ## Configuration

      config :legion,
        max_concurrent_evaluations: 16,
        max_evaluations_per_principal: 4

    - `:max_concurrent_evaluations` - how many evaluations the node runs at
      once (default: `System.schedulers_online/0`)
    - `:max_evaluations_per_principal` - how many of them one principal runs
      at once, so one caller can't make everyone else's evaluations time out
      (default: half of `:max_concurrent_evaluations`, at least 1)

  Both are positive integers, read when `Legion` starts. An agent's
  principal is the `:principal` option of `Legion.start_link/2`, which its
  sub-agents inherit. Without one, only the node cap applies.
  Async tests that run many evaluations at once with short
  `sandbox_timeout`s may need a higher cap in `config/test.exs`.

  Size `:max_concurrent_evaluations` to the node's memory: an evaluation can
  hold twice its `sandbox_max_heap`, its heap plus the binaries it
  references. A slot also carries its sub-agents' evaluations (see below),
  up to 1 + 2 x `max_sub_agents` for long-lived sub-agents plus a
  `parallel/2` batch, and more when those delegate in turn. It stays taken
  until the last of them ends.

  ## Waiting for a slot

  Evaluations waiting for a slot get one first come, first served, but one
  whose principal is already at its cap doesn't hold up those behind it.
  The wait counts against the `sandbox_timeout`: the evaluation gets what
  is left of it. When no slot frees up in time, the code does not run and
  the caller gets `{:error, "evaluation timed out after <timeout> ms waiting
  for a free evaluation slot; the code did not run, so try again"}`. It gets
  the same error when the slot server fails during the wait.

  ## Sub-agents run on their parent's slot

  An evaluation that waits on a sub-agent, through
  `Legion.Tools.AgentTool.call/2` or `Legion.Tools.AgentTool.parallel/2`,
  would deadlock if the sub-agent's evaluation needed a slot of its own
  while such parents held every slot. So an evaluation runs on the slot of
  any evaluation under way in its caller, or in a process its caller
  descends from through `$callers`. That covers sub-agents, code a tool
  evaluates and processes a tool starts. When the parent is still waiting
  for a slot, the sub-agent's evaluation waits too and joins the parent's
  slot once the parent gets one. A slot frees up when the last evaluation
  on it ends.
  """

  use GenServer

  # A tuple, so no `:vault` keyword list an application passes can set or
  # shadow it.
  @principal_key {__MODULE__, :principal}

  defstruct [
    :limit,
    :limit_per_principal,
    taken: 0,
    taken_by: %{},
    slots: %{},
    holders: %{},
    waiting: []
  ]

  @doc false
  # The principal of the evaluations the calling process and its descendants
  # run, for an agent the `:principal` it was started with.
  def principal, do: Vault.get(@principal_key)

  @doc false
  def put_principal(principal), do: Vault.unsafe_put(@principal_key, principal)

  @doc false
  def start_link(options) do
    GenServer.start_link(__MODULE__, options, name: __MODULE__)
  end

  @doc false
  # Runs `fun` on a slot, passing it the milliseconds of `timeout` the wait
  # left, and returns what it returns, or `:timeout` when `fun` never ran:
  # no slot freed up while time was left, or the server failed mid-call.
  def run(timeout, fun) when is_function(fun, 1) do
    deadline = deadline(timeout)

    case take(deadline) do
      :granted ->
        try do
          start(fun, remaining(deadline))
        after
          release()
        end

      :unavailable ->
        fun.(remaining(deadline))

      :timeout ->
        :timeout
    end
  end

  defp take(deadline) do
    case Process.whereis(__MODULE__) do
      nil ->
        :unavailable

      server ->
        lineage = [self() | Process.get(:"$callers", [])]

        try do
          GenServer.call(server, {:take, lineage, principal(), deadline}, :infinity)
        catch
          :exit, _reason -> :timeout
        end
    end
  end

  defp start(_fun, 0), do: :timeout
  defp start(fun, budget), do: fun.(budget)

  defp release do
    GenServer.call(__MODULE__, :release, :infinity)
  catch
    :exit, _reason -> :ok
  end

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  @impl GenServer
  def init(options) do
    limit = setting(options, :max_concurrent_evaluations, System.schedulers_online())
    limit_per_principal = setting(options, :max_evaluations_per_principal, max(div(limit, 2), 1))

    {:ok, %__MODULE__{limit: limit, limit_per_principal: limit_per_principal}}
  end

  defp setting(options, key, default) do
    case Keyword.get_lazy(options, key, fn -> Application.get_env(:legion, key, default) end) do
      value when is_integer(value) and value > 0 ->
        value

      other ->
        raise ArgumentError,
              "expected #{inspect(key)} to be a positive integer, got: #{inspect(other)}"
    end
  end

  @impl GenServer
  def handle_call({:take, lineage, principal, deadline}, {pid, _tag} = from, state) do
    waiter = %{
      from: from,
      pid: pid,
      monitor: Process.monitor(pid),
      lineage: lineage,
      principal: principal,
      timer: nil
    }

    cond do
      slot = held_slot(state, lineage) ->
        {:noreply, state |> join(slot) |> grant(waiter, slot)}

      free?(state, principal) and not Enum.any?(state.waiting, &free?(state, &1.principal)) ->
        {slot, state} = open(state, principal)
        {:noreply, grant(state, waiter, slot)}

      true ->
        waiter = %{waiter | timer: expire_at(deadline, waiter.monitor)}
        {:noreply, %{state | waiting: state.waiting ++ [waiter]}}
    end
  end

  def handle_call(:release, {pid, _tag}, state), do: {:reply, :ok, release(state, pid)}

  @impl GenServer
  def handle_info({:expire, monitor}, state) do
    case drop_waiter(state, monitor) do
      {nil, state} ->
        {:noreply, state}

      {waiter, state} ->
        Process.demonitor(monitor, [:flush])
        GenServer.reply(waiter.from, :timeout)
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, pid, _reason}, state) do
    case state.holders do
      %{^pid => %{monitor: ^monitor}} ->
        {:noreply, release(state, pid)}

      _holders ->
        {waiter, state} = drop_waiter(state, monitor)
        if waiter, do: cancel_timer(waiter.timer)
        {:noreply, state}
    end
  end

  defp held_slot(state, lineage) do
    Enum.find_value(lineage, fn pid ->
      with %{slot: slot} <- state.holders[pid], do: slot
    end)
  end

  defp free?(%{taken: taken, limit: limit}, _principal) when taken >= limit, do: false
  defp free?(_state, nil), do: true

  defp free?(state, principal),
    do: Map.get(state.taken_by, principal, 0) < state.limit_per_principal

  defp open(state, principal) do
    slot = make_ref()

    state = %{
      state
      | taken: state.taken + 1,
        taken_by: count_principal(state.taken_by, principal, 1),
        slots: Map.put(state.slots, slot, %{evaluations: 1, principal: principal})
    }

    {slot, state}
  end

  defp join(state, slot), do: update_in(state.slots[slot].evaluations, &(&1 + 1))

  # `slot` already counts the waiter's evaluation. Holders are keyed by pid:
  # `Legion.Sandbox.Runner.run/3` blocks until its evaluation ends, so a
  # process runs at most one at a time.
  defp grant(state, waiter, slot) do
    cancel_timer(waiter.timer)
    GenServer.reply(waiter.from, :granted)
    state = put_in(state.holders[waiter.pid], %{monitor: waiter.monitor, slot: slot})

    {joining, waiting} = Enum.split_with(state.waiting, &(waiter.pid in &1.lineage))

    for joiner <- joining, reduce: %{state | waiting: waiting} do
      state -> state |> join(slot) |> grant(joiner, slot)
    end
  end

  defp release(state, pid) do
    case Map.pop(state.holders, pid) do
      {nil, _holders} ->
        state

      {%{monitor: monitor, slot: slot}, holders} ->
        Process.demonitor(monitor, [:flush])
        leave(%{state | holders: holders}, slot)
    end
  end

  defp leave(state, slot) do
    case state.slots[slot] do
      %{evaluations: 1, principal: principal} ->
        wake(%{
          state
          | taken: state.taken - 1,
            taken_by: count_principal(state.taken_by, principal, -1),
            slots: Map.delete(state.slots, slot)
        })

      _shared ->
        update_in(state.slots[slot].evaluations, &(&1 - 1))
    end
  end

  defp wake(state) do
    case Enum.find(state.waiting, &free?(state, &1.principal)) do
      nil ->
        state

      waiter ->
        {slot, state} =
          open(%{state | waiting: List.delete(state.waiting, waiter)}, waiter.principal)

        state |> grant(waiter, slot) |> wake()
    end
  end

  defp count_principal(taken_by, nil, _change), do: taken_by

  defp count_principal(taken_by, principal, change) do
    case Map.get(taken_by, principal, 0) + change do
      0 -> Map.delete(taken_by, principal)
      count -> Map.put(taken_by, principal, count)
    end
  end

  defp drop_waiter(state, monitor) do
    case Enum.split_with(state.waiting, &(&1.monitor == monitor)) do
      {[waiter], waiting} -> {waiter, %{state | waiting: waiting}}
      {[], _waiting} -> {nil, state}
    end
  end

  defp expire_at(:infinity, _monitor), do: nil

  defp expire_at(deadline, monitor),
    do: Process.send_after(self(), {:expire, monitor}, remaining(deadline))

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)
end
