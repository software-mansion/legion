defmodule Legion.Cancellation do
  @moduledoc false
  # The cancel protocol behind `Legion.cancel/2`.
  #
  # A cancel is a `GenServer.call/3` to the agent. An idle agent answers it
  # in `handle_call/3`. A busy one runs its turn in its own process, so it
  # sees the call only while it waits: on an LLM request, run through
  # `run/1`, or on an evaluation, in `Legion.Sandbox.Runner`. Each wait
  # matches `call?/1` and hands the call to `interrupt/2`, which asks the
  # handler the agent installed with `listen/2` what the ref means. When it
  # names the work in progress, the wait's `stop` ends what it waits on and
  # the signal is thrown, for the code that knows how far the turn got to
  # catch with `signal?/1`. Code between waits runs to completion first.
  #
  # The cancel stays recorded until `listen/2` returns: a host's catch-all,
  # in an eval guard or a custom sandbox, may swallow the signal, and the
  # canceller has already heard `:ok`, so every later wait throws it again.
  #
  # `before_start/1` marks the steps before some work starts, such as an
  # eval guard's review before the code runs: a cancel there throws a second
  # signal, which `signal?/1` matches too and `unstarted?/1` tells apart,
  # since none of the work happened.

  alias Legion.Telemetry

  @request :"$legion_cancel"
  @signal {__MODULE__, :cancelled}
  @unstarted {__MODULE__, :cancelled_before_start}
  @handler_key {__MODULE__, :handler}
  @cancelled_key {__MODULE__, :cancelled}

  defguard request?(request)
           when is_tuple(request) and tuple_size(request) == 2 and elem(request, 0) == @request

  defguard call?(message)
           when is_tuple(message) and tuple_size(message) == 3 and
                  elem(message, 0) == :"$gen_call" and request?(elem(message, 2))

  defguard signal?(value) when value == @signal or value == @unstarted

  defguard unstarted?(value) when value == @unstarted

  @doc false
  # Asks `agent` to cancel the requests made under `ref`. One that is not
  # alive, or stops before it answers, has nothing left to cancel; a timeout
  # or an unreachable node exits, as `GenServer.call/3` does.
  def request(agent, ref, timeout) do
    GenServer.call(agent, {@request, ref}, timeout)
  catch
    :exit, {:timeout, _call} = reason -> :erlang.raise(:exit, reason, __STACKTRACE__)
    :exit, {{:nodedown, _node}, _call} = reason -> :erlang.raise(:exit, reason, __STACKTRACE__)
    :exit, {_reason, {GenServer, :call, _args}} -> {:error, :not_found}
  end

  @doc false
  # Runs `fun` with `handler` answering the cancel calls its waits see.
  # `handler` takes a call's ref and returns `:cancel` when the ref names the
  # work `fun` does, or the reply for the canceller otherwise.
  def listen(handler, fun) when is_function(handler, 1) and is_function(fun, 0) do
    previous = Process.put(@handler_key, handler)

    try do
      fun.()
    after
      Process.delete(@cancelled_key)

      if previous,
        do: Process.put(@handler_key, previous),
        else: Process.delete(@handler_key)
    end
  end

  @doc false
  # The reply to a cancel the agent received outside any wait.
  def answer({@request, ref}, handler), do: handler.(ref)

  @doc false
  # Answers a cancel call a wait received. When it names the work in
  # progress, `stop` ends what the wait waits on, the cancel is recorded, the
  # canceller hears `:ok` and the signal is thrown; otherwise the wait goes
  # on.
  def interrupt({:"$gen_call", from, {@request, ref}}, stop) when is_function(stop, 0) do
    case Process.get(@handler_key, &not_found/1).(ref) do
      :cancel ->
        stop.()
        Process.put(@cancelled_key, true)
        GenServer.reply(from, :ok)
        throw(@signal)

      answer ->
        GenServer.reply(from, answer)
    end
  end

  @doc false
  # Throws the signal again when the work in progress was cancelled and
  # something swallowed it, so the next wait does not start.
  def throw_if_cancelled do
    if cancelled?(), do: throw(@signal), else: :ok
  end

  @doc false
  def cancelled?, do: Process.get(@cancelled_key, false)

  @doc false
  # Runs `fun`, a step before some work starts, and throws the signal that
  # says the work never started when a cancel lands during it, or has by
  # the time it returns because something in it swallowed the signal. A
  # step that waits without `run/1`, as a host's own eval guard does, leaves
  # the cancels sent meanwhile in the mailbox, so they are answered here,
  # before the work starts.
  def before_start(fun) when is_function(fun, 0) do
    result = fun.()
    answer_pending()
    if cancelled?(), do: throw(@unstarted), else: result
  catch
    :throw, @signal -> throw(@unstarted)
  end

  defp answer_pending do
    receive do
      call when call?(call) ->
        interrupt(call, fn -> :ok end)
        answer_pending()
    after
      0 -> :ok
    end
  end

  @doc false
  # Runs `fun` in a task the current process waits on, so a cancel can cut
  # it off, when a handler listens; inline otherwise. The task runs under
  # the caller's OpenTelemetry context and span frames, and what `fun`
  # raises, throws or exits with is raised again here.
  def run(fun) when is_function(fun, 0) do
    throw_if_cancelled()

    if Process.get(@handler_key) do
      carried = Telemetry.carry()

      task =
        Task.async(fn ->
          try do
            {:returned, Telemetry.with_carried(carried, fun)}
          catch
            kind, reason -> {:raised, kind, reason, __STACKTRACE__}
          end
        end)

      await(task)
    else
      fun.()
    end
  end

  defp await(%Task{ref: ref} = task) do
    receive do
      {^ref, {:returned, value}} ->
        Process.demonitor(ref, [:flush])
        value

      {^ref, {:raised, kind, reason, stacktrace}} ->
        Process.demonitor(ref, [:flush])
        :erlang.raise(kind, reason, stacktrace)

      {:DOWN, ^ref, :process, _pid, reason} ->
        exit(reason)

      call when call?(call) ->
        interrupt(call, fn -> Task.shutdown(task, :brutal_kill) end)
        await(task)
    end
  end

  defp not_found(_ref), do: {:error, :not_found}
end
