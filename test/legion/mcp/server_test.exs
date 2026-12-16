defmodule Legion.MCP.ServerTest do
  # Agents the server starts share one named supervisor.
  use ExUnit.Case, async: false

  alias Anubis.Server.{Component, Context, Frame, Handlers}
  alias Legion.MCP.Server
  alias Legion.RateLimiter.{ExceededError, Policy, Rule}
  alias Legion.Sandbox.Lua
  alias Legion.Store.Payload
  alias Legion.Test.Support.{LocalTool, MathAgent, MathTool, MemoryStore, VaultTool}

  defmodule MathMCP do
    use Legion.MCP.Server, agent: MathAgent, name: "math", version: "1.2.3"
  end

  defmodule ConfiguredAgent do
    @moduledoc "Agent with a short sandbox timeout and per-call variables."
    use Legion.Agent

    def tools, do: [MathTool]
    def config, do: %{sandbox_timeout: 1_000, binding_scope: :iteration}
  end

  defmodule ConfiguredMCP do
    use Legion.MCP.Server, agent: ConfiguredAgent, name: "configured", version: "0.1.0"
  end

  defmodule EndlessAgent do
    @moduledoc "Agent whose evals never time out."
    use Legion.Agent

    def config, do: %{sandbox_timeout: :infinity}
  end

  defmodule EndlessMCP do
    use Legion.MCP.Server, agent: EndlessAgent, name: "endless", version: "0.1.0"
  end

  defmodule PatientMCP do
    use Legion.MCP.Server, agent: ConfiguredAgent, name: "patient", version: "0.1.0"

    def request_timeout, do: 10
  end

  defmodule CustomPromptAgent do
    @moduledoc "Agent with a hand-written prompt."
    use Legion.Agent

    def system_prompt, do: "Do exactly as I say."
  end

  defmodule CustomPromptMCP do
    use Legion.MCP.Server, agent: CustomPromptAgent, name: "custom", version: "0.1.0"
  end

  defmodule VaultAgent do
    @moduledoc "Agent whose tool reports what its process was seeded with."
    use Legion.Agent

    def tools, do: [VaultTool]
  end

  defmodule DenyingLimiter do
    @moduledoc "Denies every call whose rule names the user `denied`."
    @behaviour Legion.RateLimiter

    @impl Legion.RateLimiter
    def enforce!(agent_id, [%Rule{identity: %{"user" => "denied"}} = rule]) do
      raise ExceededError,
        agent_id: agent_id,
        identity: rule.identity,
        policy: rule.policy,
        usage: %{agents: 1, tokens: nil, evals: 30},
        violations: [:max_evals]
    end

    def enforce!(_agent_id, _rules), do: :ok
  end

  defmodule UserMCP do
    use Legion.MCP.Server, agent: VaultAgent, name: "users", version: "0.1.0"

    # The bearer token's subject is the user; the session id plays no part.
    def session(frame) do
      user = frame.context.auth.sub
      rule = %Rule{identity: %{"user" => user}, policy: %Policy{window_ms: 1_000, max_evals: 30}}

      [
        store: MemoryStore,
        agent_id: "mcp:user:" <> user,
        vault: [current_user: user, token: frame.context.auth[:token]],
        rate_limit: [limiter: DenyingLimiter, rules: [rule]]
      ]
    end
  end

  defmodule DeniedAnonymousMCP do
    use Legion.MCP.Server, agent: MathAgent, name: "denied-anonymous", version: "0.1.0"

    def session(_frame) do
      rule = %Rule{
        identity: %{"user" => "denied"},
        policy: %Policy{window_ms: 1_000, max_agents: 1}
      }

      [rate_limit: [limiter: DenyingLimiter, rules: [rule]]]
    end
  end

  defmodule TeamMCP do
    use Legion.MCP.Server, agent: VaultAgent, name: "team", version: "0.1.0"

    def session(frame) do
      auth = frame.context.auth
      token = if auth[:token], do: [token: auth.token], else: []

      [store: MemoryStore, agent_id: "mcp:team:1", vault: [current_user: auth.sub] ++ token]
    end
  end

  defmodule ShortLivedMCP do
    use Legion.MCP.Server, agent: MathAgent, name: "short", version: "0.1.0"

    def session(_frame), do: [store: MemoryStore, agent_id: "mcp:user:short", idle_timeout: 50]
  end

  defmodule SlowAgent do
    @moduledoc "Agent whose tool can outlast the transport."
    use Legion.Agent

    def tools, do: [Legion.Test.Support.SlowTool]
  end

  defmodule AnonymousSlowMCP do
    use Legion.MCP.Server, agent: SlowAgent, name: "anonymous-slow", version: "0.1.0"
  end

  defmodule ForgetfulSlowAgent do
    @moduledoc "Agent whose tool can outlast the transport, and whose variables do not persist."
    use Legion.Agent

    def tools, do: [Legion.Test.Support.SlowTool]
    def config, do: %{binding_scope: :iteration}
  end

  defmodule ForgetfulSlowMCP do
    use Legion.MCP.Server, agent: ForgetfulSlowAgent, name: "forgetful-slow", version: "0.1.0"
  end

  defmodule SharedSlowMCP do
    use Legion.MCP.Server, agent: SlowAgent, name: "shared-slow", version: "0.1.0"

    def request_timeout, do: 200
    def session(_frame), do: [store: MemoryStore, agent_id: "mcp:user:slow"]
  end

  defmodule ElixirAgent do
    @moduledoc "Agent that delegates work from the Elixir sandbox."
    use Legion.Agent

    def tools, do: [Legion.Tools.AgentTool]
    def config, do: %{sandbox: Legion.Sandbox.Elixir}
  end

  defmodule ElixirMCP do
    use Legion.MCP.Server, agent: ElixirAgent, name: "elixir", version: "0.1.0"
  end

  defmodule PresetMCP do
    use Legion.MCP.Server, agent: MathAgent, name: "preset", version: "0.1.0"

    def session(_frame), do: [store: MemoryStore, agent_id: "mcp:user:preset"]
  end

  defmodule ElixirSessionMCP do
    use Legion.MCP.Server, agent: MathAgent, name: "elixir-session", version: "0.1.0"

    def session(_frame), do: [sandbox: Legion.Sandbox.Elixir]
  end

  defmodule AgentToolAgent do
    @moduledoc "Agent that delegates work."
    use Legion.Agent

    def tools, do: [Legion.Tools.AgentTool, LocalTool]
  end

  defmodule AgentToolMCP do
    use Legion.MCP.Server, agent: AgentToolAgent, name: "agent-tool", version: "0.1.0"
  end

  defmodule PresetAgentToolMCP do
    use Legion.MCP.Server, agent: AgentToolAgent, name: "preset-agent-tool", version: "0.1.0"

    def session(_frame), do: [store: MemoryStore, agent_id: "mcp:user:preset"]
  end

  defmodule HumanToolAgent do
    @moduledoc "Agent that asks a human and does math."
    use Legion.Agent

    def tools, do: [Legion.Tools.HumanTool, MathTool]
  end

  defmodule HumanToolMCP do
    use Legion.MCP.Server, agent: HumanToolAgent, name: "human-tool", version: "0.1.0"
  end

  defmodule FullDocsAgent do
    @moduledoc "Agent that wants its tools embedded in full."
    use Legion.Agent

    def tools, do: [MathTool]
    def config, do: %{tool_docs: :inline}
  end

  defmodule FullDocsMCP do
    use Legion.MCP.Server, agent: FullDocsAgent, name: "full", version: "0.1.0"
  end

  defmodule WordySandbox do
    @moduledoc "Lua sandbox whose rules run past any host's tool description cap."
    @behaviour Legion.Sandbox

    @impl true
    defdelegate check(code, allowed), to: Lua
    @impl true
    defdelegate execute(code, timeout, allowed, bindings, limits), to: Lua
    @impl true
    defdelegate binding_names(bindings), to: Lua

    @impl true
    def prompt_info do
      %{Lua.prompt_info() | constraints: String.duplicate("- Rule. ", 400)}
    end
  end

  defmodule WordyAgent do
    @moduledoc "Agent on a sandbox with too many rules."
    use Legion.Agent

    def config, do: %{sandbox: WordySandbox}
  end

  defmodule WordyMCP do
    use Legion.MCP.Server, agent: WordyAgent, name: "wordy", version: "0.1.0"
  end

  setup do
    start_supervised!(MemoryStore)
    start_supervised!({DynamicSupervisor, name: Legion.AgentSupervisor, strategy: :one_for_one})
    start_supervised!({Registry, keys: :duplicate, name: Legion.MCP.Sessions})
    start_supervised!(Legion.MCP.Admission)
    :ok
  end

  defp frame(session_id \\ "session-1", auth \\ nil) do
    context = %Context{session_id: session_id, client_info: %{"name" => "host"}, auth: auth}
    %Frame{context: context}
  end

  # A request under the stateless protocol, which Anubis's HTTP transport
  # serves in a session of its own. `admission` is what `Legion.MCP.Plug`
  # assigns.
  defp stateless_frame(admission \\ nil, auth \\ nil) do
    context = %Context{
      session_id: "request-#{System.unique_integer([:positive])}",
      client_info: %{},
      auth: auth,
      remote_ip: {127, 0, 0, 1},
      protocol_module: Anubis.Protocol.V2026_07_28
    }

    frame = %Frame{context: context}
    if admission, do: Frame.assign(frame, :legion_mcp_admission, admission), else: frame
  end

  defp handle(text),
    do: Regex.run(~r/Agent handle: ([A-Za-z0-9_-]+)\./, text, capture: :all_but_first)

  defp initialized(server, frame) do
    {:ok, frame} = server.init(%{}, frame)
    frame
  end

  defp repl(server, frame, code, arguments \\ %{}) do
    request = %{
      "method" => "tools/call",
      "params" => %{"name" => "repl", "arguments" => Map.put(arguments, "code", code)}
    }

    {:reply, %{"content" => content, "isError" => error?}, %Frame{} = frame} =
      Handlers.handle(request, server, frame)

    {error?, Enum.map_join(content, "\n", & &1["text"]), frame}
  end

  defp wait_for_anonymous_agent(frame) do
    Server.anonymous_agent(frame) ||
      (
        Process.sleep(1)
        wait_for_anonymous_agent(frame)
      )
  end

  defp only_agent do
    case DynamicSupervisor.which_children(Legion.AgentSupervisor) do
      [{_id, pid, _type, _modules}] ->
        pid

      [] ->
        Process.sleep(1)
        only_agent()
    end
  end

  # The eval starts only once the call has set up the agent's watcher.
  defp wait_until_evaluating(agent) do
    with {:current_stacktrace, stacktrace} <- Process.info(agent, :current_stacktrace),
         true <- List.keymember?(stacktrace, Legion.Sandbox.Runner, 0) do
      :ok
    else
      _starting ->
        Process.sleep(1)
        wait_until_evaluating(agent)
    end
  end

  defp wait_until_busy(agent_id) do
    with {:ok, pid} <- Legion.lookup(agent_id),
         {:current_stacktrace, stacktrace} <- Process.info(pid, :current_stacktrace),
         true <- List.keymember?(stacktrace, Legion.AgentServer, 0) do
      :ok
    else
      _waiting ->
        Process.sleep(1)
        wait_until_busy(agent_id)
    end
  end

  defp help(server, frame, arguments) do
    request = %{
      "method" => "tools/call",
      "params" => %{"name" => "help", "arguments" => arguments}
    }

    {:reply, %{"content" => [%{"text" => text}], "isError" => error?}, %Frame{} = frame} =
      Handlers.handle(request, server, frame)

    {error?, text, frame}
  end

  describe "generated server" do
    test "exposes repl and help" do
      tools = MathMCP.__components__(:tool)
      assert tools |> Enum.map(& &1.name) |> Enum.sort() == ["help", "repl"]

      repl = Enum.find(tools, &(&1.name == "repl"))
      assert repl.input_schema["required"] == ["code"]

      help = Enum.find(tools, &(&1.name == "help"))
      assert help.input_schema["required"] in [nil, []]
    end

    test "reports the given name and version" do
      assert MathMCP.server_info() == %{"name" => "math", "version" => "1.2.3"}
    end

    test "requires an agent" do
      assert_raise KeyError, fn ->
        Code.compile_string("""
        defmodule AgentlessMCP do
          use Legion.MCP.Server, name: "x", version: "1"
        end
        """)
      end
    end
  end

  describe "server_instructions/0" do
    test "describes the agent, its tools, the language and the repl tool" do
      instructions = MathMCP.server_instructions()

      assert instructions =~ "An agent that does math."
      assert instructions =~ "- `MathTool` - This is math tool moduledoc."
      assert instructions =~ "Lua"
      assert instructions =~ "`repl`"
      assert instructions =~ "`help`"
      refute instructions =~ "performs math operations"
    end

    test "tool_docs: :inline in the agent config embeds the tools" do
      instructions = FullDocsMCP.server_instructions()

      assert instructions =~ "### MathTool"
      assert instructions =~ "performs math operations"
    end

    test "tells the model how long variables live" do
      assert MathMCP.server_instructions() =~ "Variables persist"
      assert ConfiguredMCP.server_instructions() =~ "Variables do not persist"
    end

    test "an agent's own system_prompt/0 is not used for MCP instructions" do
      instructions = CustomPromptMCP.server_instructions()

      assert instructions =~ "Agent with a hand-written prompt."
      assert instructions =~ "`repl`"
      refute instructions =~ "Do exactly as I say."
    end
  end

  describe "request_timeout/0" do
    test "is the sandbox timeout plus thirty seconds" do
      assert ConfiguredMCP.request_timeout() == 31_000
    end

    test "has no default for a sandbox without a timeout" do
      assert_raise ArgumentError, ~r/request_timeout\/0/, fn ->
        EndlessMCP.request_timeout()
      end
    end
  end

  defmodule VerboseAgent do
    @moduledoc "An agent whose purpose statement runs long. " <>
                 String.duplicate("It does math, and it says so at length. ", 60)
    use Legion.Agent
    def tools, do: [MathTool]
  end

  defmodule VerboseMCP do
    use Legion.MCP.Server, agent: VerboseAgent, name: "verbose", version: "0.1.0"
  end

  defmodule UncheckedMCP do
    use Legion.MCP.Server,
      agent: VerboseAgent,
      name: "unchecked",
      version: "0.1.0",
      instructions_budget: :infinity
  end

  defmodule RoomyMCP do
    use Legion.MCP.Server,
      agent: VerboseAgent,
      name: "roomy",
      version: "0.1.0",
      instructions_budget: 100_000
  end

  describe "instructions_budget" do
    import ExUnit.CaptureLog

    test "warns at child_spec time when the instructions exceed the budget" do
      log = capture_log(fn -> VerboseMCP.child_spec(transport: :stdio) end)

      assert log =~ "VerboseMCP: server instructions are"
      assert log =~ "cap them at 2048"
      assert log =~ "stop reading after"
      assert log =~ "drops the sections: Available Tools"
      assert log =~ "instructions_budget:"
    end

    test "warns when the repl tool description exceeds the budget" do
      # Not through child_spec: WordySandbox is not Legion.Sandbox.Lua, so that refuses first.
      log = capture_log(fn -> Server.check_instructions(WordyMCP, 2048) end)

      assert log =~ "WordyMCP: repl tool description is"
      assert log =~ "cap them at 2048"
    end

    test "is quiet with a budget the instructions fit, or :infinity" do
      assert capture_log(fn -> RoomyMCP.child_spec(transport: :stdio) end) == ""
      assert capture_log(fn -> UncheckedMCP.child_spec(transport: :stdio) end) == ""
    end
  end

  describe "repl tool description" do
    test "carries the sandbox language and its rules" do
      description = Component.get_description(MathMCP.Repl)

      assert description =~ "Run Lua code"
      assert description =~ String.trim(Lua.prompt_info().constraints)
    end

    test "says whether variables persist" do
      assert Component.get_description(MathMCP.Repl) =~ "Variables persist"

      assert Component.get_description(ConfiguredMCP.Repl) =~
               "Variables do not persist"
    end
  end

  describe "help tool" do
    test "with no tool lists every tool with a summary" do
      frame = initialized(MathMCP, frame())

      assert {false, text, _frame} = help(MathMCP, frame, %{})
      assert text =~ "- `MathTool` - This is math tool moduledoc."
      assert text =~ "- `Help` -"
    end

    test "with a tool name returns its full reference" do
      frame = initialized(MathMCP, frame())

      assert {false, text, _frame} = help(MathMCP, frame, %{"tool" => "MathTool"})
      assert text =~ "### MathTool"
      assert text =~ "performs math operations"
    end

    test "with an unknown name returns the list instead" do
      frame = initialized(MathMCP, frame())

      assert {false, text, _frame} = help(MathMCP, frame, %{"tool" => "Nope"})
      assert text =~ "No tool named"
      assert text =~ "- `MathTool` -"
    end

    test "answers from the agent's docs without starting the session's agent" do
      frame = initialized(MathMCP, frame())

      assert {false, text, frame} = help(MathMCP, frame, %{"tool" => ~s|x") os.exit(|})
      assert text =~ "No tool named"
      assert text =~ "- `MathTool` -"
      refute Server.anonymous_agent(frame)
    end

    test "is no evaluation: a rate-limited session still reads it" do
      frame = initialized(UserMCP, frame("host", %{sub: "denied"}))

      assert {false, text, _frame} = help(UserMCP, frame, %{})
      assert text =~ "- `Help` -"
    end

    test "is an MCP call span naming the tool, with the agent id once the session has one" do
      ref = attach([[:legion, :mcp, :call, :start], [:legion, :mcp, :call, :stop]])
      frame = initialized(MathMCP, frame("session-9"))

      assert {false, _text, _frame} = help(MathMCP, frame, %{"tool" => "MathTool"})

      assert_received {^ref, [:legion, :mcp, :call, :start],
                       %{
                         agent: MathAgent,
                         agent_id: nil,
                         session_id: "session-9",
                         tool: "MathTool"
                       }}

      assert_received {^ref, [:legion, :mcp, :call, :stop], %{success: true, tool: "MathTool"}}

      named = initialized(UserMCP, frame("host", %{sub: "alice"}))
      assert {false, _text, _frame} = help(UserMCP, named, %{})

      assert_received {^ref, [:legion, :mcp, :call, :start],
                       %{agent_id: "mcp:user:alice", tool: nil}}
    end
  end

  describe "session tool_docs" do
    test "over MCP Help is in the sandbox whatever the agent's tool_docs" do
      frame = initialized(FullDocsMCP, frame())

      assert {false, text, frame} = repl(FullDocsMCP, frame, "return Help == nil")
      assert text =~ "false"

      assert {false, text, _frame} = help(FullDocsMCP, frame, %{"tool" => "MathTool"})
      assert text =~ "### MathTool"
    end
  end

  describe "child_spec/1" do
    test "gives the transport the server's request_timeout" do
      %{start: {_, _, [_, opts]}} = ConfiguredMCP.child_spec(transport: :stdio)
      assert opts[:request_timeout] == 31_000
      assert opts[:transport] == :stdio
    end

    test "uses an overridden request_timeout/0" do
      %{start: {_, _, [_, opts]}} = PatientMCP.child_spec(transport: :stdio)
      assert opts[:request_timeout] == 10
    end

    test "keeps an explicit request_timeout" do
      %{start: {_, _, [_, opts]}} =
        ConfiguredMCP.child_spec(transport: :stdio, request_timeout: 10)

      assert opts[:request_timeout] == 10
    end

    @tag capture_log: true
    test "fails the supervisor it starts under for an agent that is not on the Lua sandbox" do
      Process.flag(:trap_exit, true)

      assert {:error, {:shutdown, {:failed_to_start_child, ElixirMCP, message}}} =
               Supervisor.start_link([{ElixirMCP, transport: :stdio}], strategy: :one_for_one)

      assert message =~ "Legion.Sandbox.Lua agents only"
      assert message =~ "ElixirAgent runs Legion.Sandbox.Elixir"
    end
  end

  describe "a tool whose mcp?/0 is false, as AgentTool" do
    test "is left out of the instructions, help and repl" do
      refute match?(
               %{start: {Server, :refuse_start, _arguments}},
               AgentToolMCP.child_spec(transport: :stdio)
             )

      refute AgentToolMCP.server_instructions() =~ "AgentTool"
      refute AgentToolMCP.server_instructions() =~ "LocalTool"

      frame = initialized(AgentToolMCP, frame())

      assert {false, text, frame} =
               repl(AgentToolMCP, frame, "return AgentTool == nil and LocalTool == nil")

      assert text =~ "true"

      assert {false, text, frame} = help(AgentToolMCP, frame, %{})
      refute text =~ "AgentTool"
      refute text =~ "LocalTool"

      assert {false, text, _frame} = help(AgentToolMCP, frame, %{"tool" => "AgentTool"})
      assert text =~ "No tool named"
    end

    test "a named agent started elsewhere with it serves calls without it, and keeps it" do
      pid = start_supervised!({AgentToolAgent, store: MemoryStore, agent_id: "mcp:user:preset"})

      frame = initialized(PresetAgentToolMCP, frame())

      assert {false, text, _frame} =
               repl(PresetAgentToolMCP, frame, "return AgentTool == nil and LocalTool == nil")

      assert text =~ "true"

      assert {:ok, text} = Legion.eval(pid, "return AgentTool == nil or LocalTool == nil")
      assert text =~ "false"
    end
  end

  describe "a named agent started elsewhere" do
    test "refuses calls while it runs another module" do
      start_supervised!({VaultAgent, store: MemoryStore, agent_id: "mcp:user:preset"})

      frame = initialized(PresetMCP, frame())

      assert {true, text, _frame} = repl(PresetMCP, frame, "return 1")
      assert text =~ "requires Legion.Test.Support.MathAgent"
      assert text =~ "VaultAgent"
    end

    test "refuses calls while it runs another sandbox" do
      start_supervised!(
        {MathAgent,
         store: MemoryStore, agent_id: "mcp:user:preset", sandbox: Legion.Sandbox.Elixir}
      )

      frame = initialized(PresetMCP, frame())

      assert {true, text, _frame} = repl(PresetMCP, frame, "1 + 1")
      assert text =~ "requires Legion.Sandbox.Lua"
    end

    test "is not taken over from the store once it stopped" do
      pid = start_supervised!({VaultAgent, store: MemoryStore, agent_id: "mcp:user:preset"})

      {:ok, _text} = Legion.eval(pid, "secret = 42")
      GenServer.stop(pid)

      frame = initialized(PresetMCP, frame())

      assert {true, text, _frame} = repl(PresetMCP, frame, "return secret")
      assert text =~ "holds a conversation of #{inspect(VaultAgent)}"
      assert {:ok, %Payload{agent_module: VaultAgent}} = MemoryStore.get("mcp:user:preset")
    end
  end

  describe "HumanTool" do
    test "is left out" do
      refute HumanToolMCP.server_instructions() =~ "HumanTool"
      assert HumanToolMCP.server_instructions() =~ "MathTool"

      frame = initialized(HumanToolMCP, frame())
      assert {false, text, _frame} = repl(HumanToolMCP, frame, "return HumanTool == nil")
      assert text =~ "true"
    end
  end

  describe "session/1 naming a sandbox" do
    test "answers the call with a tool error unless it is Lua" do
      frame = initialized(ElixirSessionMCP, frame())

      assert {true, text, _frame} = repl(ElixirSessionMCP, frame, "return 1")
      assert text =~ "Legion.Sandbox.Lua agents only"
    end
  end

  describe "anonymous sessions" do
    test "a session's first call starts its agent, later calls keep its variables" do
      frame = initialized(MathMCP, frame())

      assert {false, _text, frame} = repl(MathMCP, frame, "x = MathTool.random_add(1, 0)")
      assert {false, text, frame} = repl(MathMCP, frame, "return x + 1")

      assert text =~ "984"
      assert text =~ "Available variables: `x`"
      assert {pid, _agent_id} = Server.anonymous_agent(frame)
      assert Process.alive?(pid)
    end

    test "sessions do not share variables" do
      first = initialized(MathMCP, frame("first"))
      second = initialized(MathMCP, frame("second"))

      assert {false, _text, _first} = repl(MathMCP, first, "x = 1")
      assert {false, text, _second} = repl(MathMCP, second, "return x")
      assert text =~ "nil"
    end

    test "the agent stops with the session" do
      frame = initialized(MathMCP, frame())
      {false, _text, frame} = repl(MathMCP, frame, "return 1")
      {pid, _agent_id} = Server.anonymous_agent(frame)

      MathMCP.terminate(:shutdown, frame)

      refute Process.alive?(pid)
    end

    test "the agent stops when its session process ends without terminate/2" do
      frame = initialized(MathMCP, frame())
      test = self()

      # Anubis runs each request in a task the session process starts.
      spawn(fn ->
        Task.await(Task.async(fn -> repl(MathMCP, frame, "return 1") end))
        send(test, {:agent, Server.anonymous_agent(frame)})
      end)

      assert_receive {:agent, {pid, _agent_id}}, 1_000
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    end

    test "a cancelled call leaves the agent with the session, so the next call queues behind it" do
      frame = initialized(AnonymousSlowMCP, frame())

      cancelled =
        Task.async(fn -> repl(AnonymousSlowMCP, frame, "SlowTool.wait(200) x = 1") end)

      {pid, agent_id} = wait_for_anonymous_agent(frame)
      wait_until_busy(agent_id)
      Task.shutdown(cancelled, :brutal_kill)

      next = Task.async(fn -> repl(AnonymousSlowMCP, frame, "return x") end)

      assert {false, text, _frame} = Task.await(next)
      assert text =~ "1"
      assert Server.anonymous_agent(frame) == {pid, agent_id}
    end

    test "every call is a span naming the session and the agent it ran in" do
      ref = attach([[:legion, :mcp, :call, :start], [:legion, :mcp, :call, :stop]])
      frame = initialized(MathMCP, frame("session-7"))

      {false, _text, frame} = repl(MathMCP, frame, "return 1")
      {true, error, _frame} = repl(MathMCP, frame, "return (")
      {_pid, agent_id} = Server.anonymous_agent(frame)

      assert_received {^ref, [:legion, :mcp, :call, :start],
                       %{
                         agent: MathAgent,
                         agent_id: ^agent_id,
                         session_id: "session-7",
                         code: "return 1"
                       }}

      assert_received {^ref, [:legion, :mcp, :call, :stop], %{success: true, code: "return 1"}}
      assert_received {^ref, [:legion, :mcp, :call, :stop], %{success: false, error: ^error}}
    end

    test "a client of 2026-07-28 over stdio, which never runs init/2, keeps its session's agent" do
      context = %Context{
        session_id: "stdio",
        client_info: %{},
        protocol_module: Anubis.Protocol.V2026_07_28
      }

      frame = %Frame{context: context}

      assert {false, _text, frame} = repl(MathMCP, frame, "x = 5")
      assert {false, text, frame} = repl(MathMCP, frame, "return x")
      assert text =~ "5"
      assert {false, _text, _frame} = help(MathMCP, frame, %{})
      assert {_pid, _agent_id} = Server.anonymous_agent(frame)
    end
  end

  describe "agent handles" do
    test "the call that starts an anonymous agent names it, and another session reaches it so" do
      first = initialized(MathMCP, frame("first"))
      second = initialized(MathMCP, frame("second"))

      assert {false, text, first} = repl(MathMCP, first, "x = 40")
      assert [handle] = handle(text)
      assert {false, text, _first} = repl(MathMCP, first, "return x")
      refute text =~ "Agent handle"

      assert {false, text, _second} = repl(MathMCP, second, "return x + 2", %{"agent" => handle})
      assert text =~ "42"
      refute text =~ "Agent handle"
    end

    test "an unknown handle is a tool error and starts no agent" do
      frame = initialized(MathMCP, frame())

      assert {true, text, frame} = repl(MathMCP, frame, "return 1", %{"agent" => "unknown"})
      assert text =~ "No agent with this handle is running here."
      assert Server.anonymous_agent(frame) == nil
      assert %{active: 0} = DynamicSupervisor.count_children(Legion.AgentSupervisor)
    end

    test "serves only the token subject it was issued to" do
      alice = initialized(MathMCP, frame("first", %{sub: "alice"}))
      alice_again = initialized(MathMCP, frame("second", %{"sub" => "alice"}))
      bob = initialized(MathMCP, frame("third", %{sub: "bob"}))
      nobody = initialized(MathMCP, frame("fourth"))

      {false, text, _alice} = repl(MathMCP, alice, "x = 7")
      [handle] = handle(text)

      for frame <- [bob, nobody] do
        assert {true, "No agent with this handle" <> _, _frame} =
                 repl(MathMCP, frame, "return x", %{"agent" => handle})
      end

      assert {false, text, _alice_again} =
               repl(MathMCP, alice_again, "return x", %{"agent" => handle})

      assert text =~ "7"
    end

    test "a token without a subject binds it to the client the token was issued to" do
      first = initialized(MathMCP, frame("first", %{sub: nil, client_id: "app-1"}))
      again = initialized(MathMCP, frame("second", %{sub: nil, client_id: "app-1"}))
      other = initialized(MathMCP, frame("third", %{sub: nil, client_id: "app-2"}))

      {false, text, _first} = repl(MathMCP, first, "x = 9")
      [handle] = handle(text)

      assert {true, "No agent with this handle" <> _, _other} =
               repl(MathMCP, other, "return x", %{"agent" => handle})

      assert {false, text, _again} = repl(MathMCP, again, "return x", %{"agent" => handle})
      assert text =~ "9"
    end

    test "an agent whose variables do not persist gets none" do
      frame = initialized(ConfiguredMCP, frame())

      assert {false, text, _frame} = repl(ConfiguredMCP, frame, "return 1")
      refute text =~ "Agent handle"
    end

    test "under the stateless protocol an agent that keeps nothing stops with its call" do
      assert {false, text, _frame} = repl(ConfiguredMCP, stateless_frame(), "return 1")
      refute text =~ "Agent handle"
      assert %{active: 0} = DynamicSupervisor.count_children(Legion.AgentSupervisor)
    end

    test "a named agent gets none, and session/1 wins over one passed" do
      alice = initialized(UserMCP, frame("host", %{sub: "alice"}))

      assert {false, text, alice} = repl(UserMCP, alice, "x = 1")
      refute text =~ "Agent handle"
      assert {false, text, _alice} = repl(UserMCP, alice, "return x", %{"agent" => "unknown"})
      assert text =~ "1"
    end

    test "under the stateless protocol the agent outlives the request that started it" do
      ref = attach([[:legion, :mcp, :call, :start]])
      test = self()

      {request, monitor} =
        spawn_monitor(fn ->
          {false, text, _frame} = repl(MathMCP, stateless_frame(), "x = 41")
          send(test, {:handle, handle(text)})
        end)

      assert_receive {:handle, [handle]}, 1_000
      assert_receive {:DOWN, ^monitor, :process, ^request, :normal}

      assert {false, text, _frame} =
               repl(MathMCP, stateless_frame(), "return x + 1", %{"agent" => handle})

      assert text =~ "42"
      assert_received {^ref, [:legion, :mcp, :call, :start], %{session_id: nil}}
    end

    test "under the stateless protocol a request killed before its reply takes its agent along" do
      for server <- [AnonymousSlowMCP, ForgetfulSlowMCP] do
        request = spawn(fn -> repl(server, stateless_frame(), "SlowTool.wait(500) x = 1") end)
        agent = only_agent()
        wait_until_evaluating(agent)
        monitor = Process.monitor(agent)

        Process.exit(request, :kill)

        assert_receive {:DOWN, ^monitor, :process, ^agent, _reason}
      end
    end

    test "a client at the plug's agent cap gets a tool error, and its agent still serves" do
      admission = %{
        client: "ann",
        limits: [max_anonymous_agents: 10_000, max_anonymous_agents_per_client: 1]
      }

      {false, text, _frame} = repl(MathMCP, stateless_frame(admission), "x = 3")
      [handle] = handle(text)

      assert {true, "You run too many agents here" <> _, _frame} =
               repl(MathMCP, stateless_frame(admission), "return 1")

      assert {false, _text, _frame} =
               repl(MathMCP, stateless_frame(%{admission | client: "bob"}), "return 1")

      assert {false, text, _frame} =
               repl(MathMCP, stateless_frame(admission), "return x", %{"agent" => handle})

      assert text =~ "3"
    end
  end

  describe "named sessions" do
    test "session/1 picks the agent from the call's auth, whatever the session id" do
      alice = initialized(UserMCP, frame("first-host", %{sub: "alice"}))
      alice_again = initialized(UserMCP, frame("second-host", %{sub: "alice"}))
      bob = initialized(UserMCP, frame("third-host", %{sub: "bob"}))

      assert {false, _text, _frame} = repl(UserMCP, alice, "x = 40")
      assert {false, text, _frame} = repl(UserMCP, alice_again, "return x + 2")
      assert text =~ "42"

      assert {false, text, _frame} = repl(UserMCP, bob, "return x")
      assert text =~ "nil"

      assert {:ok, alice_pid} = Legion.lookup("mcp:user:alice")
      assert {:ok, bob_pid} = Legion.lookup("mcp:user:bob")
      assert alice_pid != bob_pid
    end

    test "every call is saved as a step of the user's conversation" do
      frame = initialized(UserMCP, frame("host", %{sub: "carol"}))

      {false, result, _frame} = repl(UserMCP, frame, "return 1 + 1")
      {true, error, _frame} = repl(UserMCP, frame, "return (")

      assert {:ok,
              %Payload{
                conversation_state: %{
                  messages: [first_action, saved_result, _second, saved_error]
                },
                usage: [%{"evals" => 1}, %{"evals" => 1}]
              }} = MemoryStore.get("mcp:user:carol")

      assert %{type: :assistant, content: content} = first_action
      assert Jason.decode!(content)["code"] == "return 1 + 1"
      assert %{type: :eval_result, content: ^result} = saved_result
      assert %{type: :error, content: ^error} = saved_error
    end

    test "a rate-limited call is a tool error and leaves no step behind" do
      frame = initialized(UserMCP, frame("host", %{sub: "denied"}))

      assert {true, "Rate limit exceeded (max_evals)." <> _, _frame} =
               repl(UserMCP, frame, "x = 1")

      assert {:ok, %Payload{conversation_state: nil, usage: []}} =
               MemoryStore.get("mcp:user:denied")
    end

    test "a session whose anonymous agent may not start gets a tool error and no agent" do
      frame = initialized(DeniedAnonymousMCP, frame())

      assert {true, "Rate limit exceeded (max_evals)." <> _, frame} =
               repl(DeniedAnonymousMCP, frame, "return 1")

      refute Server.anonymous_agent(frame)
      assert %{active: 0} = DynamicSupervisor.count_children(Legion.AgentSupervisor)
    end

    test "the vault follows every call" do
      first = initialized(UserMCP, frame("host", %{sub: "frank", token: "morning"}))
      second = initialized(UserMCP, frame("host", %{sub: "frank", token: "evening"}))

      assert {false, text, _frame} = repl(UserMCP, first, "return VaultTool.token()")
      assert text =~ "morning"
      assert {false, text, _frame} = repl(UserMCP, second, "return VaultTool.token()")
      assert text =~ "evening"
    end

    test "the call that starts a shared agent leaves no vault behind" do
      admin = initialized(TeamMCP, frame("admin", %{sub: "admin", token: "secret"}))
      guest = initialized(TeamMCP, frame("guest", %{sub: "guest"}))

      assert {false, text, _frame} = repl(TeamMCP, admin, "return VaultTool.token()")
      assert text =~ "secret"
      assert {false, text, _frame} = repl(TeamMCP, guest, "return VaultTool.token()")
      refute text =~ "secret"
    end

    test "concurrent sessions on one agent serialise, and every step is kept" do
      frames = for host <- 1..4, do: initialized(UserMCP, frame("host-#{host}", %{sub: "grace"}))

      results =
        frames
        |> Task.async_stream(fn frame -> repl(UserMCP, frame, "x = (x or 0) + 1 return x") end)
        |> Enum.map(fn {:ok, {error?, text, _frame}} -> {error?, text} end)

      assert Enum.all?(results, &match?({false, _text}, &1))

      assert {:ok, %Payload{conversation_state: %{messages: messages, bindings: bindings}}} =
               MemoryStore.get("mcp:user:grace")

      assert length(messages) == 8
      assert List.keyfind(bindings, "x", 0) == {"x", 4}
    end

    test "a call that times out behind a busy agent never runs" do
      busy = initialized(SharedSlowMCP, frame("host-1"))
      queued = initialized(SharedSlowMCP, frame("host-2"))

      assert {false, _text, _frame} = repl(SharedSlowMCP, busy, "return 0")

      slow =
        Task.async(fn -> repl(SharedSlowMCP, busy, "SlowTool.wait(300) slow_done = true") end)

      wait_until_busy("mcp:user:slow")

      for task <- [Task.async(fn -> repl(SharedSlowMCP, queued, "ran = true") end), slow] do
        assert {true, "The call timed out after 200 ms." <> _, _frame} = Task.await(task)
      end

      assert {false, text, _frame} = repl(SharedSlowMCP, busy, "return {slow_done, ran}")
      assert text =~ ~s([true])
      refute text =~ "ran"
    end

    test "an agent stopped for idleness continues from the store on the next call" do
      frame = initialized(ShortLivedMCP, frame())

      assert {false, _text, _frame} = repl(ShortLivedMCP, frame, "x = 41")
      {:ok, pid} = Legion.lookup("mcp:user:short")
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 500

      assert {false, text, _frame} = repl(ShortLivedMCP, frame, "return x + 1")
      assert text =~ "42"
      assert {:ok, restarted} = Legion.lookup("mcp:user:short")
      assert restarted != pid
    end

    test "a step that cannot be saved is a tool error and is forgotten" do
      frame = initialized(UserMCP, frame("host", %{sub: "heidi"}))
      {false, _text, _frame} = repl(UserMCP, frame, "x = 1")

      MemoryStore.fail_saves(true)

      assert {true, "The code ran, but the step could not be saved." <> _, _frame} =
               repl(UserMCP, frame, "x = 2")

      MemoryStore.fail_saves(false)
      assert {false, text, _frame} = repl(UserMCP, frame, "return x")
      assert text =~ "1"

      # The forgotten step still counts towards :max_evals.
      assert {:ok, %Payload{usage: usage}} = MemoryStore.get("mcp:user:heidi")

      assert [%{"message_index" => 0}, %{"message_index" => nil}, %{"message_index" => 2}] =
               usage
    end

    test "nothing is left in the frame to stop with the session" do
      frame = initialized(UserMCP, frame("host", %{sub: "erin"}))
      {false, _text, frame} = repl(UserMCP, frame, "return 1")

      assert :ok = UserMCP.terminate(:shutdown, frame)
      assert {:ok, _pid} = Legion.lookup("mcp:user:erin")
    end
  end

  defp attach(events) do
    ref = make_ref()
    test_pid = self()
    id = "server-test-#{inspect(ref)}"

    :telemetry.attach_many(
      id,
      events,
      fn event, _measurements, metadata, _ -> send(test_pid, {ref, event, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    ref
  end

  describe "agent/2" do
    test "starts the agent under Legion.AgentSupervisor and finds it again by its id" do
      opts = [store: MemoryStore, agent_id: "mcp-shared"]
      {:ok, pid} = Server.agent(MathAgent, opts)

      assert Server.agent(MathAgent, opts) == {:ok, pid}
      assert {:ok, ^pid} = Legion.lookup("mcp-shared")

      children = DynamicSupervisor.which_children(Legion.AgentSupervisor)
      assert Enum.any?(children, &match?({_id, ^pid, :worker, _modules}, &1))
    end
  end
end
