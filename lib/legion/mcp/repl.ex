if Code.ensure_loaded?(Anubis.Server) do
  defmodule Legion.MCP.Repl do
    @moduledoc """
    The `repl` tool of a `Legion.MCP.Server`.

    Its description tells the host which language the sandbox runs, whether
    variables persist between calls, and the sandbox rules in full. Those
    depend on the agent, so each server gets its own copy, `MyApp.MCP.Repl`,
    defined by `use Legion.MCP.Server`.
    """

    alias Anubis.Server.Frame
    alias Legion.Agent
    alias Legion.MCP.Server

    defmacro __using__(opts) do
      agent = Keyword.fetch!(opts, :agent)
      server = Keyword.fetch!(opts, :server)

      quote do
        use Anubis.Server.Component, type: :tool

        schema do
          field :code, :string, required: true, description: "Code to execute in the sandbox"

          field :agent, :string,
            description: "Agent handle from an earlier result, to keep using its variables"
        end

        @impl true
        def description, do: unquote(__MODULE__).description(unquote(agent))

        @impl true
        def execute(params, frame),
          do: unquote(__MODULE__).execute(unquote(server), params, frame)
      end
    end

    @doc false
    # What the host reads about `repl`: the language, whether variables
    # survive between calls, and the sandbox rules in full, since the
    # instructions under `tool_docs: :on_demand` no longer carry them.
    def description(agent) do
      config = Agent.resolve_config(agent)
      info = config.sandbox.prompt_info()

      variables =
        if config.binding_scope == :iteration,
          do: "Variables do not persist between calls.",
          else:
            "Variables persist across calls to one agent: when a result names an agent " <>
              "handle, pass it as `agent` on later calls."

      """
      Run #{info.language} code in this server's sandbox and see its result. Call the tools the \
      server instructions list as `Name.fun(...)`. #{variables}

      #{info.language} rules:
      #{String.trim_trailing(info.constraints)}
      """
    end

    @doc false
    # The host's code, run as one step of the agent the call names or the
    # session's.
    def execute(server, %{code: code} = params, %Frame{} = frame),
      do: Server.run(server, frame, code, Map.get(params, :agent))
  end
end
