if Code.ensure_loaded?(Anubis.Server) do
  defmodule Legion.MCP.Help do
    @moduledoc """
    The `help` tool of a `Legion.MCP.Server`.

    It answers from the agent's tool docs, so each server gets its own copy,
    `MyApp.MCP.Help`, defined by `use Legion.MCP.Server`.
    """

    alias Anubis.Server.Frame
    alias Anubis.Server.Response
    alias Legion.MCP.Server
    alias Legion.Telemetry

    defmacro __using__(opts) do
      server = Keyword.fetch!(opts, :server)

      quote do
        use Anubis.Server.Component, type: :tool

        schema do
          field :tool, :string,
            description: "Tool name as listed in the server instructions; omit to list all tools"
        end

        @impl true
        def description, do: unquote(__MODULE__).description()

        @impl true
        def execute(params, frame),
          do: unquote(__MODULE__).execute(unquote(server), params, frame)
      end
    end

    @doc false
    def description do
      """
      Full reference for one of this server's tools: its functions, arguments and return \
      shapes. Call it with `tool` set to a name from the server instructions; with no `tool` \
      it lists every tool with a one-line summary. Inside `repl`, `Help.help(Name)` and \
      `Help.help()` return the same text as a string you can search or slice in code; prefer \
      that when you are already writing code.
      """
    end

    @doc false
    # Answered from the agent's tool docs, not by the agent: a lookup is no
    # step of the conversation and no evaluation to rate limit.
    def execute(server, params, %Frame{} = frame) do
      name = Map.get(params, :tool)

      metadata = %{
        agent: server.__legion_agent__(),
        agent_id: Server.session_agent_id(server, frame),
        session_id: Server.telemetry_session_id(frame),
        mcp_tool: "help",
        tool: name
      }

      Telemetry.span([:legion, :mcp, :call], metadata, fn ->
        text = Server.tool_help(server, name)
        {{:reply, Response.text(Response.tool(), text), frame}, %{success: true, result: text}}
      end)
    end
  end
end
