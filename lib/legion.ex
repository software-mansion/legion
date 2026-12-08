defmodule Legion do
  @external_resource "README.md"
  @moduledoc "README.md"
             |> File.read!()
             |> String.split("<!-- MDOC -->")
             |> Enum.fetch!(1)

  use Supervisor

  alias Legion.{AgentIndex, AgentServer, Telemetry}
  alias Legion.Store.Payload

  @doc """
  Starts Legion's supervisor.

  Add it to your application's supervision tree after dependencies required by
  its configured recovery stores. For a Repo-backed store, place it after your
  Repo.

  ## Examples

      defmodule MyApp.Application do
        use Application

        def start(_type, _args) do
          children = [
            MyApp.Repo,
            Legion
          ]

          Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
        end
      end
  """
  def start_link(opts) when is_list(opts) do
    Supervisor.start_link(__MODULE__, nil, name: __MODULE__)
  end

  @doc false
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor
    }
  end

  @impl Supervisor
  def init(_opts) do
    children = [
      {Legion.Recovery, Application.fetch_env(:legion, :recovery)},
      {Registry, keys: :duplicate, name: Legion.MCP.Sessions},
      {DynamicSupervisor, name: Legion.AgentSupervisor, strategy: :one_for_one}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc """
  Runs an agent on a single task and returns the result.

  Starts a temporary agent process, blocks until the task completes, then stops it.
  Accepts the same `opts` as `start_link/2`, so a one-off run can resume and
  persist a conversation by passing `:store` and `:agent_id`. Passing `:store`
  overrides the globally configured store for this agent; see `Legion.Store`.

  When a live process already owns the given `:agent_id`, the task is sent to
  that process instead and it is left running afterwards.

  ## Examples

      {:ok, summary} = Legion.execute(ResearchAgent, "Summarize the Elixir getting started guide")
      {:cancel, :reached_max_iterations} = Legion.execute(ResearchAgent, "impossible task")
      {:ok, reply} = Legion.execute(ChatAgent, "next question", store: MyApp.AgentStore, agent_id: "user_42:chat_7")
  """
  def execute(agent_module, task, opts \\ []) do
    case AgentServer.start_link(agent_module, opts) do
      {:ok, pid} ->
        result = AgentServer.call(pid, task)
        GenServer.stop(pid)
        result

      {:error, {:already_started, pid}} ->
        AgentServer.call(pid, task)

      {:error, {:rate_limited, violations}} ->
        {:cancel, {:rate_limited, violations}}

      {:error, reason} ->
        raise "could not start #{inspect(agent_module)}: #{inspect(reason)}"
    end
  end

  @doc """
  Starts a long-lived agent process.

  The agent is linked to the caller, so one started from a LiveView dies with
  it. To keep one running, start it under a `DynamicSupervisor`:

      DynamicSupervisor.start_child(MyApp.AgentSupervisor, {ChatAgent, vault: [current_user: user]})

  A supervised agent doesn't share the caller's Vault, so pass what its tools
  need with `:vault`.

  ## Options
    - `:store`, `:agent_id` - persist the conversation across restarts; see `Legion.Store`.
      When supplied, `:agent_id` must be a valid UTF-8 string.
      A store set globally with `config :legion, :store, MyApp.AgentStore` applies to
      every agent, so you need only pass `:agent_id`. If a store is in effect but no
      `:agent_id` is given, Legion generates one - read it back with `get_agent_id/1`.
      An agent ID can belong to at most one live process across connected nodes,
      and to one agent module: starting another module under an ID the store
      holds a conversation for returns `{:error, {:agent_module_mismatch, stored}}`.
    - `:rate_limit` - a keyword list with `:limiter` and `:rules`, a list of
      `Legion.RateLimiter.Rule`s pairing an identity (for example,
      `%{"ip" => "203.0.113.42"}`) with a policy, checked for every turn by a
      `Legion.RateLimiter`, and for `:max_agents` when the agent starts. The
      limiter and a default policy can be set globally; rules are given here. Rules without a
      limiter raise, and a limiter without rules runs the agent without rate
      limiting and logs a warning unless `rules: []` opts out on purpose. A
      denied start returns `{:error, {:rate_limited, violations}}` and leaves
      no process and nothing saved; a denied turn returns
      `{:cancel, {:rate_limited, violations}}`. See `Legion.RateLimiter`.
    - `:vault` - a keyword list put in the agent process's `Vault`, where its
      tools and sandbox read it with `Vault.get/1`. The way to hand an agent
      something request-specific, a current user say, when it is not started
      from the process that holds it.
    - `:idle_timeout` - milliseconds without a call after which the agent stops
      normally. With a store, its state is on record and a later start under
      the same `:agent_id` continues it (default: `:infinity`).
    - Any config overrides (`:model`, `:max_iterations`, etc.)

  ## Examples

      {:ok, pid} = Legion.start_link(AssistantAgent)
      {:ok, pid} = Legion.start_link(ChatAgent, store: MyApp.AgentStore, agent_id: "user_42:chat_7")
      {:ok, pid} = Legion.start_link(ChatAgent, agent_id: "user_42:chat_7")   # store from app config

      {:ok, pid} =
        Legion.start_link(ChatAgent,
          rate_limit: [
            limiter: MyApp.RateLimiter,
            rules: [
              %Legion.RateLimiter.Rule{
                identity: %{"ip" => "203.0.113.42"},
                policy: %Legion.RateLimiter.Policy{
                  window_ms: :timer.minutes(1),
                  max_agents: 10,
                  max_tokens: 100_000
                }
              }
            ]
          ]
        )
  """
  def start_link(agent_module, opts \\ []) when is_atom(agent_module) do
    AgentServer.start_link(agent_module, opts)
  end

  @doc """
  Sends a message to a running agent and waits for the result.

  An agent answers one request at a time, in the order they arrive; a request
  sent while it is busy waits its turn.

  The third argument is a timeout in milliseconds, or a keyword list:

    - `:timeout` - how long to wait (default: `:infinity`)
    - `:ref` - any term other than `nil` naming this request, so `cancel/2`
      can stop it; `make_ref/0` gives one no other request has

  ## Examples

      {:ok, pid} = Legion.start_link(AssistantAgent)
      {:ok, answer} = Legion.call(pid, "What is the capital of France?")
      {:ok, follow_up} = Legion.call(pid, "And its population?", 30_000)
  """
  def call(pid, message, timeout_or_options \\ :infinity) do
    AgentServer.call(pid, message, timeout_or_options)
  end

  @doc """
  Cancels the request made with `call/3` under `ref`, whether it is running or
  still waiting for the agent. Its caller gets `{:cancel, :cancelled}`, and the
  agent keeps running and goes on with the requests after it.

  A request still waiting is dropped and leaves no trace. A running one stops
  at its next wait: an LLM request, the review of a `Legion.EvalGuard.LLM`
  guard, or code running in `Legion.Sandbox.Runner`, as it does in the bundled
  sandboxes. That wait is cut off at once. The work between waits, such as
  store saves and the rate limit check, runs to completion; a custom sandbox
  that does not use `Runner` is cancelled only once its code returns. A turn
  that `resume/2` or `recover/2` finishes has no request to cancel and runs to
  completion too.

  The sub-agents the turn started stop with it unless `:binding_scope` is
  `:conversation`. The conversation keeps its prompt and the steps the turn
  finished. If the cancel stopped code that had started running, the
  message with that code stays, followed by a note telling the model the
  code was stopped and what it already did stands; otherwise, the eval
  guard's review included, a note tells it the request was cancelled. What
  code already did, a tool's write say, is not undone.

  The usage of the agent's own LLM requests already answered counts; the
  sub-agents the cancel stops lose the usage of their unfinished turns,
  except what a `:step` store already saved. The request cut off reports
  none, though the provider may bill its input, so the turn records an
  estimate of it: an entry with `"estimated" => true`, `"message_index" => nil`,
  and the input at four bytes a token as `"input_tokens"` and
  `"total_tokens"`. It counts toward a `Legion.RateLimiter` `:max_tokens` cap.

  Waits up to `timeout` milliseconds, or `:infinity`, for the agent to
  answer. A busy agent answers at its turn's next wait, so one saving to a
  slow store can take a while. On timeout, or when the agent's node cannot
  be reached, the caller exits, as with `GenServer.call/3`; after a timeout
  the cancel can still take effect later.

  Returns `:ok`, or `{:error, :not_found}` when the agent has no request
  under `ref`: one that already finished, or one sent from another process
  that has not reached the agent yet. An agent that is not alive, or stops
  before it answers, has nothing to cancel and returns `{:error, :not_found}`
  too. Every request with that `ref` is cancelled.

  ## Examples

  A LiveView with a stop button:

      def handle_event("ask", %{"question" => question}, socket) do
        %{agent: agent} = socket.assigns
        ref = make_ref()
        socket = start_async(socket, :reply, fn -> Legion.call(agent, question, ref: ref) end)
        {:noreply, assign(socket, :reply_ref, ref)}
      end

      def handle_event("stop", _params, socket) do
        Legion.cancel(socket.assigns.agent, socket.assigns.reply_ref)
        {:noreply, socket}
      end

      def handle_async(:reply, {:ok, {:cancel, :cancelled}}, socket) do
        {:noreply, put_flash(socket, :info, "Stopped")}
      end
  """
  def cancel(pid, ref, timeout \\ 5_000) when not is_nil(ref) do
    AgentServer.cancel(pid, ref, timeout)
  end

  @doc """
  Runs `code` in a running agent's sandbox and returns what the agent's model
  would read: the result, or the error.

  This is the agent without its model. Nothing is sent to an LLM: the code is
  taken as the agent's own step and evaluated with its tools, sandbox limits,
  eval guard and variables, then appended to the conversation and persisted
  like a turn. It is what `Legion.MCP.Server` runs for a host's model, and what a
  console or a test can use to drive an agent by hand. Variables persist
  between calls unless `:binding_scope` is `:iteration`, and the model's next
  turn sees them whatever the scope.

  Returns `{:ok, text}` with the formatted result, `{:error, text}` when the
  code failed to check, was refused or raised, or when the step could not be
  saved to the store after it ran, and `{:cancel, {:rate_limited, violations}}`
  when a rate limit denied the call before it ran.

  An agent whose `action_types/0` allow neither `"eval_and_continue"` nor
  `"eval_and_complete"` runs no code, so it refuses every call with
  `{:error, text}`, before the rate limit and without saving a step. So is
  code that is not valid UTF-8 or longer than the agent's
  `:max_message_length`, since it would be kept in the conversation.

  ## Options

    - `:vault` - a keyword list put in the agent process's `Vault` for this
      call only, for tools to read; the per-call form of the `:vault` option
      of `start_link/2`. The agent's vault is restored after the call, and
      the keys Legion sets itself (`:agent_id`, `:parent_agent_id`,
      `:agent_module`, `:sandbox`, `:store`, `:rate_limit`, `:sub_agents`)
      are ignored
    - `:require_agent` - an agent module. If the agent was started from a
      different module, the call returns `{:error, text}` and nothing runs
      or is saved
    - `:require_sandbox` - a sandbox module. If the agent runs a different
      sandbox, the call is refused the same way
    - `:exclude_tools` - tool modules left out for this call only, or a
      function given each of the agent's tools that returns `true` for those
      to leave out: the code cannot call them and `Help` does not list them
    - `:timeout` - how long to wait for the call (default: `:infinity`)

  ## Examples

      {:ok, pid} = Legion.start_link(MathAgent)
      {:ok, text} = Legion.eval(pid, "x = MathTool.add(1, 2)")
      {:ok, text} = Legion.eval(pid, "return x * 2")
      {:error, text} = Legion.eval(pid, "return (")
      {:ok, text} = Legion.eval(pid, "return Reports.mine()", vault: [current_user: user])
  """
  def eval(pid, code, opts \\ []) when is_binary(code) and is_list(opts) do
    AgentServer.eval(pid, code, opts)
  end

  @doc """
  Sends a message to a running agent without waiting for a result.

  ## Examples

      {:ok, pid} = Legion.start_link(ReportAgent)
      Legion.cast(pid, "Generate the weekly report and email it")
  """
  def cast(pid, message) do
    AgentServer.cast(pid, message)
  end

  @doc """
  Returns the conversation history from a running agent.

  ## Examples

      {:ok, pid} = Legion.start_link(AssistantAgent)
      {:ok, _} = Legion.call(pid, "Hello")
      messages = Legion.get_messages(pid)
  """
  def get_messages(pid) do
    AgentServer.get_messages(pid)
  end

  @doc """
  Returns the valid UTF-8 string id of a running agent. Always set - Legion
  generates one when none is passed.

  When a store is configured but you let Legion generate the id, capture it
  with this to resume the same conversation on a later start.

  ## Examples

      {:ok, pid} = Legion.start_link(ChatAgent)
      agent_id = Legion.get_agent_id(pid)
  """
  def get_agent_id(pid) do
    AgentServer.get_agent_id(pid)
  end

  @doc """
  Whether `pid` - typically one returned by `lookup/1` - is alive.
  Accepts `nil` and returns `false`.

  Checks local processes directly and processes on connected nodes through RPC.
  An unreachable remote node returns `false`.

  ## Examples

      case Legion.lookup("user_42:chat_7") do
        {:ok, pid} -> Legion.running?(pid)
        :error -> false
      end
  """
  def running?(pid) when is_pid(pid) do
    if node(pid) == node() do
      Process.alive?(pid)
    else
      :rpc.call(node(pid), :erlang, :is_process_alive, [pid]) == true
    end
  rescue
    ArgumentError -> false
  end

  def running?(_other), do: false

  @doc """
  Looks up the live process for an agent id.

  `agent_id` must be a valid UTF-8 string. Raises `ArgumentError` otherwise.

  Uses Legion's cluster-wide runtime index as the source of truth for the
  `agent_id -> pid` mapping. Returns `{:ok, pid}` when the agent is currently
  registered on any connected node, or `:error` when no live process owns
  `agent_id`.

  ## Examples

      {:ok, pid} = Legion.lookup("user_42:chat_7")
      :error = Legion.lookup("missing_agent_id")
  """
  def lookup(agent_id) do
    if not is_binary(agent_id) or not String.valid?(agent_id) do
      raise ArgumentError, ":agent_id must be a valid UTF-8 string, got: #{inspect(agent_id)}"
    end

    case AgentIndex.lookup(agent_id) do
      {:ok, pid} -> {:ok, pid}
      _ -> :error
    end
  end

  @doc """
  Resumes a persisted conversation.

  `agent_id` must be a valid UTF-8 string. Raises `ArgumentError` otherwise.

  Loads the persisted conversation with the store's `c:Legion.Store.get/1` to
  determine its agent module,
  then atomically starts it under the same `agent_id`. If a live process already
  owns that ID, returns the existing pid instead. A new process restores the
  conversation and, when it stopped mid-turn, finishes that turn in the
  background: from a saved checkpoint when one exists, or from a prompt with
  nothing after it. Otherwise it waits for the next message.

  `opts` are passed through to `start_link/2`. Rate-limit rules are not
  persisted, so the resumed agent is checked on its later turns only when
  `:rate_limit` is passed here again; otherwise it runs without rate limiting.
  The vault is not persisted either, so pass `:vault` again.

  Pass `:store` or configure one globally. Returns:

    - `{:ok, pid}` when a new process starts or one already owns `agent_id`
    - `{:error, :not_resumable}` when the store has no payload containing an
      agent module for `agent_id`
    - `{:error, reason}` when the process cannot start

  Raises when no store is available.

  ## Examples

      {:ok, pid} = Legion.resume("user_42:chat_7")
      {:ok, pid} = Legion.resume("user_42:chat_7", store: MyApp.AgentStore)
      {:ok, pid} = Legion.resume("user_42:chat_7", vault: [current_user: user])

      {:error, :not_resumable} =
        Legion.resume("missing_chat", store: MyApp.AgentStore)
  """
  def resume(agent_id, opts \\ []) do
    if not is_binary(agent_id) or not String.valid?(agent_id) do
      raise ArgumentError, ":agent_id must be a valid UTF-8 string, got: #{inspect(agent_id)}"
    end

    store = store!(opts, :resume)

    case store.get(agent_id) do
      {:ok, %Payload{agent_module: agent_module}} when not is_nil(agent_module) ->
        case AgentServer.start_link(
               agent_module,
               Keyword.merge(opts, agent_id: agent_id, store: store, start_mode: :resume)
             ) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          {:error, reason} -> {:error, reason}
        end

      _ ->
        {:error, :not_resumable}
    end
  end

  @doc """
  Recovers an interrupted persisted run and waits for it to finish.

  `agent_id` must be a valid UTF-8 string. Raises `ArgumentError` otherwise.

  An interrupted run is signaled by a stored payload with `status: :running`. In addition
  only runs without `parent_agent_id` are recoverable, since sub-agents are not restarted. Unlike
  `resume/2`, a live agent is not returned.

  The agent is only driven to completion, the executor result is not returned. `:ok` means
  only that the temporary agent process stopped normally.

  Pass `:store` or configure one globally. Other options are passed through to
  `start_link/2`. Rate-limit rules are not persisted and the recovered run only
  finishes the interrupted turn before stopping, so it is never rate-limited
  and `:rate_limit` defaults to `[rules: []]`. Returns:

    - `:ok` when the temporary process stops normally
    - `{:error, reason}` when the temporary process stops abnormally
    - `{:error, :already_running}` when a recoverable run already has a live process
    - `{:error, :not_recoverable}` when there is no stored payload with an agent
      module, or when the stored payload is not an interrupted run

  Raises when no store is available.

  ## Examples

      :ok = Legion.recover("user_42:chat_7", store: MyApp.AgentStore)

      {:error, :already_running} =
        Legion.recover("active_chat", store: MyApp.AgentStore)

      {:error, :not_recoverable} =
        Legion.recover("completed_chat", store: MyApp.AgentStore)
  """
  def recover(agent_id, opts \\ []) do
    if not is_binary(agent_id) or not String.valid?(agent_id) do
      raise ArgumentError, ":agent_id must be a valid UTF-8 string, got: #{inspect(agent_id)}"
    end

    store = store!(opts, :recover)

    with {:ok,
          %Payload{agent_module: agent_module, status: :running, parent_agent_id: nil} = payload}
         when not is_nil(agent_module) <- store.get(agent_id),
         true <- AgentServer.unfinished_turn?(payload.conversation_state) do
      # The recovered turn is never checked, so opt out of rate limiting to
      # keep a globally configured limiter from warning once per recovery.
      opts =
        opts
        |> Keyword.put_new(:rate_limit, rules: [])
        |> Keyword.merge(agent_id: agent_id, store: store, start_mode: :recover)

      case AgentServer.start_monitor(agent_module, opts) do
        {:ok, {pid, ref}} ->
          receive do
            {:DOWN, ^ref, :process, ^pid, :normal} -> :ok
            {:DOWN, ^ref, :process, ^pid, reason} -> {:error, reason}
          end

        {:error, {:already_started, _pid}} ->
          {:error, :already_running}

        {:error, reason} ->
          {:error, reason}
      end
    else
      _ -> {:error, :not_recoverable}
    end
  end

  defp store!(opts, operation) do
    Keyword.get(opts, :store) || Vault.get(:store) || Application.get_env(:legion, :store) ||
      raise ArgumentError,
            "#{operation}/2 requires a :store - pass one or set `config :legion, :store, MyStore`"
  end

  @doc """
  Runs multiple agent tasks concurrently and collects results.

  Returns `{:ok, results}` if all succeed, or the first `{:cancel, reason}`.

  ## Examples

      # Run two agents in parallel
      {:ok, [research, analysis]} =
        Legion.parallel([
          {ResearchAgent, "Find recent Elixir blog posts"},
          {AnalysisAgent, "Summarize market trends"}
        ])

      # With a timeout (in milliseconds)
      {:ok, results} =
        Legion.parallel(
          [{FastAgent, "task 1"}, {FastAgent, "task 2"}],
          30_000
        )
  """
  def parallel(tasks, timeout \\ :infinity) when is_list(tasks) do
    otel_ctx = Telemetry.capture_context()

    tasks
    |> Enum.map(fn {agent, task} -> Task.async(fn -> execute_in(otel_ctx, agent, task) end) end)
    |> Task.await_many(timeout)
    |> collect_results()
  end

  @doc """
  Runs agent tasks sequentially, threading each result to the next step.

  Each step is `{agent, task}` where `task` is a string or a function
  that receives the previous result and returns a task string.

  Halts early if any step returns `{:cancel, reason}`.

  ## Examples

      # Static tasks — each runs independently
      {:ok, final} =
        Legion.pipeline([
          {ResearchAgent, "Find info about Elixir OTP"},
          {WriterAgent, "Write a blog post about OTP"}
        ])

      # Thread results — each step receives the previous result
      {:ok, post} =
        Legion.pipeline([
          {ResearchAgent, "Find recent Elixir news"},
          {WriterAgent, fn research -> "Write a summary based on: \#{research}" end},
          {EditorAgent, fn draft -> "Polish this draft: \#{draft}" end}
        ])
  """
  def pipeline(steps) when is_list(steps) do
    Enum.reduce_while(steps, {:ok, nil}, fn
      {agent, task}, _acc when is_binary(task) ->
        continue_or_halt(execute(agent, task))

      {agent, fun}, {:ok, prev} when is_function(fun, 1) ->
        continue_or_halt(execute(agent, fun.(prev)))

      {_agent, task}, _acc ->
        raise ArgumentError,
              "expected task to be a binary or a function/1, got: #{inspect(task)}"
    end)
  end

  @doc """
  Chains an agent task after a previous result.

  Useful for piping from `parallel/2` or `pipeline/1`.

  ## Examples

      # Chain after parallel
      Legion.parallel([
        {ResearchAgent, "Find Elixir news"},
        {ResearchAgent, "Find Erlang news"}
      ])
      |> Legion.then(WriterAgent, fn results ->
        "Summarize these findings: \#{inspect(results)}"
      end)

      # Passes through cancellations
      {:cancel, reason} |> Legion.then(WriterAgent, fn _ -> "ignored" end)
      #=> {:cancel, reason}
  """
  def then({:ok, result}, agent, fun) when is_function(fun, 1) do
    execute(agent, fun.(result))
  end

  def then({:cancel, _} = cancelled, _agent, _fun), do: cancelled

  # Task processes start without the caller's OpenTelemetry context.
  defp execute_in(otel_ctx, agent, task),
    do: Telemetry.with_context(otel_ctx, fn -> execute(agent, task) end)

  defp continue_or_halt({:ok, _} = ok), do: {:cont, ok}
  defp continue_or_halt({:cancel, _} = cancel), do: {:halt, cancel}

  defp collect_results(results) do
    case Enum.find(results, &match?({:cancel, _}, &1)) do
      nil -> {:ok, Enum.map(results, fn {:ok, v} -> v end)}
      cancel -> cancel
    end
  end
end
