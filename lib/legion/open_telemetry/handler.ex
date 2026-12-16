defmodule Legion.OpenTelemetry.Handler do
  @moduledoc false

  # Turns Legion's `:telemetry` events into OpenTelemetry spans and span
  # events:
  #
  #   * `[:legion, :agent, :message]` -> `invoke_agent <agent>`
  #   * `[:legion, :sandbox, :eval]`  -> `execute_tool sandbox`
  #   * `[:legion, :iteration]`       -> the current iteration number, plus an
  #     `iteration N` span with `iteration_spans: true`
  #   * `[:legion, :llm, :request]`   -> no span (ReqLLM's `chat` is one); its
  #     outcome feeds `legion.retry`
  #   * `[:legion, :mcp, :call]`      -> `tools/call <tool>`, a server span in
  #     the MCP session process keyed by the MCP session id
  #
  # Every Legion span starts and stops in the same process, strictly nested, so
  # the open spans live on a stack in the process dictionary. Each span is made
  # the current OpenTelemetry span while it is open, so `chat` spans and
  # anything the tool code traces nest under it.

  require Logger

  alias Legion.OpenTelemetry.Attributes

  @handler_id "legion-otel"
  @stack_key {__MODULE__, :stack}
  @conversation_key {__MODULE__, :conversation}

  @events [
    [:legion, :agent, :message, :start],
    [:legion, :agent, :message, :stop],
    [:legion, :agent, :message, :exception],
    [:legion, :iteration, :start],
    [:legion, :iteration, :stop],
    [:legion, :iteration, :exception],
    [:legion, :llm, :request, :start],
    [:legion, :llm, :request, :stop],
    [:legion, :llm, :request, :exception],
    [:legion, :sandbox, :eval, :start],
    [:legion, :sandbox, :eval, :stop],
    [:legion, :sandbox, :eval, :exception],
    [:legion, :eval_guard, :denied],
    [:legion, :mcp, :call, :start],
    [:legion, :mcp, :call, :stop],
    [:legion, :mcp, :call, :exception]
  ]

  def attach(config) do
    :telemetry.attach_many(@handler_id, @events, &__MODULE__.handle_event/4, config)
  end

  def detach, do: :telemetry.detach(@handler_id)

  @doc """
  Legion attributes for a `chat` span started in this process: the agent and
  the iteration the LLM request belongs to. Outside the agent process, such as
  in tool code, only the session the context carries; empty outside a turn.
  """
  def chat_attributes do
    case find(:agent) do
      nil ->
        with_session(%{}, inherited_session())

      agent ->
        attributes = agent.agent |> Attributes.agent(agent.agent_id) |> with_session(agent)

        case find(:iteration) do
          nil -> attributes
          iteration -> Map.put(attributes, :"legion.iteration", iteration.number)
        end
    end
  end

  @doc false
  # The frames `chat_attributes/0` reads, for a task that makes an LLM request
  # for the turn. Their context tokens stay behind: they restore this
  # process's context only.
  def chat_frames do
    for %{kind: kind} = frame <- stack(), kind in [:agent, :iteration], do: %{frame | token: nil}
  end

  @doc false
  def adopt_chat_frames(frames), do: put_stack(frames)

  # A raising handler gets detached by `:telemetry`, so failures are logged
  # and swallowed instead.
  def handle_event(event, measurements, meta, config) do
    discard_stale(config)
    handle(event, measurements, meta, config)
  rescue
    exception -> log_failure(event, :error, exception, __STACKTRACE__, config)
  catch
    kind, reason -> log_failure(event, kind, reason, __STACKTRACE__, config)
  end

  defp log_failure(event, kind, reason, stacktrace, config) do
    attachment = config[:attachment]

    if Process.put({__MODULE__, :logged, event}, attachment) != attachment do
      Logger.warning(
        "Legion.OpenTelemetry failed to handle #{inspect(event)}: " <>
          Exception.format(kind, reason, stacktrace)
      )
    end

    :ok
  end

  # -- invoke_agent --

  defp handle([:legion, :agent, :message, :start], _measurements, meta, config) do
    name = "invoke_agent " <> Attributes.agent_name(meta.agent)
    # A sub-agent inherits the session of the turn that called it, so every
    # span of a trace carries the same `session.id`.
    session = inherited_session() || meta[:agent_id]
    attributes = meta |> Attributes.invoke_agent_start(config) |> with_session(session)

    span =
      case conversation_parent(meta, session, config) do
        nil -> config[:tracer].start_span(name, attributes, config)
        parent -> start_child_span(parent, name, attributes, config)
      end

    push(%{
      kind: :agent,
      config: config,
      span: span,
      token: attach_span(span, session),
      agent: meta.agent,
      agent_id: meta[:agent_id],
      session: session,
      model: nil
    })
  end

  defp handle([:legion, :agent, :message, :stop], _measurements, meta, config) do
    with %{} = frame <- pop(:agent) do
      closing(frame, fn -> end_agent(frame, meta, config) end)
    end
  end

  defp handle([:legion, :agent, :message, :exception], _measurements, meta, config) do
    with %{} = frame <- pop(:agent) do
      closing(frame, fn -> fail(frame, meta, config) end)
    end
  end

  # -- iterations --

  defp handle([:legion, :iteration, :start], _measurements, meta, config) do
    close_enclosing_iteration(meta.iteration, config)
  after
    # Even if closing the enclosing iteration fails, so the stack keeps in
    # step with the executor.
    push_iteration(meta.iteration, config)
  end

  defp handle([:legion, :iteration, :stop], _measurements, meta, config) do
    with %{} = frame <- pop(:iteration) do
      closing(frame, fn ->
        put_action(frame.span, meta[:action], config)
        put_cancelled(frame.span, meta[:status], config)
      end)
    end
  end

  defp handle([:legion, :iteration, :exception], _measurements, meta, config) do
    # Without a span (`iteration_spans: false`) the frame holds no context either.
    with %{span: span} = frame when not is_nil(span) <- pop(:iteration) do
      closing(frame, fn -> fail(frame, meta, config) end)
    end
  end

  # -- LLM requests --

  defp handle([:legion, :llm, :request, :start], _measurements, meta, _config) do
    update(:agent, &%{&1 | model: meta[:model]})
    update(:iteration, &%{&1 | llm: :pending})
  end

  defp handle([:legion, :llm, :request, :stop], _measurements, meta, _config) do
    outcome =
      cond do
        meta[:status] == :cancel -> {:error, "cancelled"}
        Map.has_key?(meta, :object) -> :ok
        Map.has_key?(meta, :usage) -> {:error, "invalid_object"}
        true -> {:error, "request_failed"}
      end

    action = if outcome == :ok, do: get_in(meta, [:object, "action"])
    update(:iteration, &%{&1 | llm: outcome, action: action})
  end

  defp handle([:legion, :llm, :request, :exception], _measurements, _meta, _config) do
    update(:iteration, &%{&1 | llm: {:error, "request_failed"}})
  end

  # -- execute_tool --

  defp handle([:legion, :sandbox, :eval, :start], _measurements, meta, config) do
    iteration =
      case find(:iteration) do
        %{number: number} -> number
        nil -> nil
      end

    update(:iteration, &%{&1 | eval: :pending})

    attributes =
      meta
      |> Attributes.execute_tool_start(iteration, config)
      |> with_session(current_session(meta))

    span = config[:tracer].start_span("execute_tool sandbox", attributes, config)

    push(%{
      kind: :eval,
      config: config,
      span: span,
      token: attach_span(span),
      agent: meta.agent
    })
  end

  defp handle([:legion, :sandbox, :eval, :stop], _measurements, meta, config) do
    with %{} = frame <- pop(:eval) do
      error_kind =
        if meta[:success],
          do: nil,
          else: Atom.to_string(meta[:error_kind] || :runtime)

      closing(frame, fn -> end_eval(frame, meta, error_kind, config) end)

      update(:iteration, &%{&1 | eval: if(error_kind, do: :error, else: :ok)})
    end
  end

  defp handle([:legion, :sandbox, :eval, :exception], _measurements, meta, config) do
    with %{} = frame <- pop(:eval) do
      closing(frame, fn -> fail(frame, meta, config) end)
      update(:iteration, &%{&1 | eval: :error})
    end
  end

  # -- MCP --

  # A `repl` or `help` call from an MCP host, in the MCP session process. The
  # MCP session id is the session: the context carries it into the agent's
  # eval and on to any agent the tool code calls.
  defp handle([:legion, :mcp, :call, :start], _measurements, meta, config) do
    session = meta[:session_id] || meta[:agent_id]
    attributes = meta |> Attributes.mcp_call_start(config) |> with_session(session)
    name = "tools/call " <> (meta[:mcp_tool] || "repl")
    span = config[:tracer].start_span(name, attributes, Keyword.put(config, :span_kind, :server))

    push(%{
      kind: :mcp,
      config: config,
      span: span,
      token: attach_span(span, session),
      agent: meta.agent
    })
  end

  defp handle([:legion, :mcp, :call, :stop], _measurements, meta, config) do
    with %{} = frame <- pop(:mcp) do
      closing(frame, fn -> end_mcp_call(frame, meta, config) end)
    end
  end

  defp handle([:legion, :mcp, :call, :exception], _measurements, meta, config) do
    with %{} = frame <- pop(:mcp) do
      closing(frame, fn -> fail(frame, meta, config) end)
    end
  end

  # -- failure events --

  defp handle([:legion, :eval_guard, :denied], _measurements, meta, config) do
    case stack() do
      [%{kind: :eval} = frame | _rest] ->
        attributes = Attributes.eval_guard_denied(meta, config)
        config[:tracer].add_event(frame.span, "legion.eval_guard.denied", attributes, config)

      _ ->
        :ok
    end
  end

  # -- helpers --

  # With `conversation_traces: true`, a turn nobody traces from outside joins
  # the agent's conversation trace. A caller's span (a request, a job, the
  # parent agent's `execute_tool`) always wins.
  defp conversation_parent(meta, session, config) do
    if config[:conversation_traces] and not current_span?() do
      key = {meta.agent, session}

      case Process.get(@conversation_key) do
        %{key: ^key, span: span} -> span
        _none -> start_conversation(key, meta, session, config)
      end
    end
  end

  # The conversation span is ended right away: OpenTelemetry exports a span only
  # when it ends, and Braintrust lists a trace only once its root has arrived,
  # so a span left open for the conversation would hide every turn until the
  # agent stops. Turns started later still parent on it.
  defp start_conversation(key, meta, session, config) do
    adapter = config[:tracer]
    name = "conversation " <> Attributes.agent_name(meta.agent)

    span =
      adapter.start_span(name, meta |> Attributes.conversation() |> with_session(session), config)

    adapter.end_span(span, config)
    Process.put(@conversation_key, %{key: key, span: span, config: config})
    span
  end

  # A turn running during a detach keeps its frames, its context and its
  # conversation span in the process dictionary, outliving the attachment.
  defp discard_stale(config) do
    attachment = config[:attachment]
    {fresh, stale} = Enum.split_while(stack(), &(&1.config[:attachment] == attachment))

    if stale != [] do
      put_stack(fresh)
      Enum.each(stale, &finish/1)
    end

    conversation = Process.get(@conversation_key)

    if conversation && conversation.config[:attachment] != attachment do
      Process.delete(@conversation_key)
    end
  end

  # The session of the running turn, or, for an eval outside one (an MCP call,
  # a direct `Legion.eval/3`), the one the context carries, else the agent it
  # runs in.
  defp current_session(meta) do
    case find(:agent) do
      %{session: session} -> session
      nil -> inherited_session() || meta[:agent_id]
    end
  end

  defp with_session(attributes, %{session: session}), do: with_session(attributes, session)

  defp with_session(attributes, session) when is_binary(session),
    do: Map.put(attributes, :"session.id", session)

  defp with_session(attributes, _no_session), do: attributes

  defp start_child_span(parent, name, attributes, config) do
    adapter = config[:tracer]

    if function_exported?(adapter, :start_child_span, 5),
      do: adapter.start_child_span(parent, name, attributes, %{kind: :internal}, config),
      else: adapter.start_span(name, attributes, config)
  end

  defp record_retry(iteration, number, config) do
    reason =
      case iteration do
        %{llm: {:error, reason}} -> reason
        %{llm: :ok, eval: nil} -> "invalid_action"
        _eval_failed -> nil
      end

    with reason when is_binary(reason) <- reason,
         %{} = agent <- find(:agent) do
      config[:tracer].add_event(
        agent.span,
        "legion.retry",
        %{"legion.retry.reason": reason, "legion.iteration": number},
        config
      )
    end
  end

  # The executor starts the next iteration from inside the previous one, so
  # the enclosing iteration is over here: close its span so iteration spans
  # come out as siblings. The same number again means the LLM is retried.
  defp close_enclosing_iteration(number, config) do
    case stack() do
      [%{kind: :iteration} = enclosing | rest] ->
        put_stack([%{enclosing | span: nil, token: nil} | rest])

        closing(enclosing, fn -> end_iteration(enclosing, number, config) end)

      _ ->
        :ok
    end
  end

  defp end_iteration(enclosing, number, config) do
    if enclosing.number == number, do: record_retry(enclosing, number, config)

    # Its stop event, which carries the action, only comes after this
    # iteration, so the action is taken from its LLM reply. An iteration that
    # evaluated code had a valid one.
    if enclosing.eval, do: put_action(enclosing.span, enclosing.action, config)
  end

  defp push_iteration(number, config) do
    span =
      with true <- config[:iteration_spans],
           %{} = agent <- find(:agent) do
        attributes =
          agent.agent |> Attributes.iteration(agent.agent_id, number) |> with_session(agent)

        config[:tracer].start_span("iteration #{number}", attributes, config)
      else
        _ -> nil
      end

    push(%{
      kind: :iteration,
      config: config,
      number: number,
      span: span,
      token: attach_span(span),
      llm: nil,
      action: nil,
      eval: nil
    })
  end

  # Records a finished turn on its span.
  defp end_agent(frame, meta, config) do
    adapter = config[:tracer]
    attributes = Attributes.invoke_agent_stop(meta, frame.model, config)
    error_type = attributes[:"error.type"]

    adapter.set_attributes(frame.span, attributes, config)
    if error_type, do: adapter.set_status(frame.span, :error, error_type, config)
  end

  defp end_eval(frame, meta, error_kind, config) do
    adapter = config[:tracer]

    if error_kind do
      message = Attributes.status_message(meta[:error], error_kind, config)
      adapter.set_status(frame.span, :error, message, config)
    end

    attributes = Attributes.execute_tool_stop(meta, config)

    attributes =
      if error_kind, do: Map.put(attributes, :"error.type", error_kind), else: attributes

    adapter.set_attributes(frame.span, attributes, config)
  end

  defp end_mcp_call(frame, meta, config) do
    adapter = config[:tracer]
    attributes = Attributes.mcp_call_stop(meta, config)

    if error_type = attributes[:"error.type"] do
      message = Attributes.status_message(meta[:error], error_type, config)
      adapter.set_status(frame.span, :error, message, config)
    end

    adapter.set_attributes(frame.span, attributes, config)
  end

  defp put_action(nil = _span, _action, _config), do: :ok
  defp put_action(_span, nil = _action, _config), do: :ok

  defp put_action(span, action, config),
    do: config[:tracer].set_attributes(span, %{"legion.action": action}, config)

  defp put_cancelled(span, :cancel, config) when not is_nil(span) do
    config[:tracer].set_attributes(span, %{"error.type": "cancelled"}, config)
    config[:tracer].set_status(span, :error, "cancelled", config)
  end

  defp put_cancelled(_span, _status, _config), do: :ok

  # Marks `frame`'s span failed from an `:exception` event.
  defp fail(frame, meta, config) do
    adapter = config[:tracer]
    error_type = Attributes.exception_type(meta[:kind], meta[:reason])
    message = Attributes.status_message(meta[:reason], error_type, config)

    adapter.set_attributes(frame.span, %{"error.type": error_type}, config)
    adapter.set_status(frame.span, :error, message, config)
  end

  # Runs `fun`, which records `frame`'s outcome, then ends the span and
  # restores the context even if `fun` raises: a span left open is never
  # exported, and its context would stay current in the agent process.
  defp closing(frame, fun) do
    fun.()
  after
    finish(frame)
  end

  # Ended under the configuration that started the span, not the current one.
  defp finish(frame) do
    if frame.span, do: frame.config[:tracer].end_span(frame.span, frame.config)
  after
    detach_span(frame.token)
  end

  # -- span stack --

  defp stack, do: Process.get(@stack_key, [])

  defp put_stack([]), do: Process.delete(@stack_key)
  defp put_stack(stack), do: Process.put(@stack_key, stack)

  defp push(frame), do: put_stack([frame | stack()])

  defp find(kind), do: Enum.find(stack(), &(&1.kind == kind))

  defp update(kind, fun) do
    {above, rest} = Enum.split_while(stack(), &(&1.kind != kind))

    case rest do
      [frame | rest] -> put_stack(above ++ [fun.(frame) | rest])
      [] -> :ok
    end
  end

  # Pops the innermost frame of `kind`. Frames above it were left open by a
  # missed stop event; they are closed so the context stack stays balanced.
  defp pop(kind) do
    {above, rest} = Enum.split_while(stack(), &(&1.kind != kind))

    case rest do
      [frame | rest] ->
        put_stack(rest)
        Enum.each(above, &finish/1)
        frame

      [] ->
        nil
    end
  end

  # -- current span --

  if Code.ensure_loaded?(OpenTelemetry.Ctx) do
    @session_key {Legion.OpenTelemetry, :session}

    # Only real span contexts become current; an adapter that hands back
    # something else (a test fake, a vendor handle) still gets its lifecycle
    # callbacks, but nothing nests under its spans.
    defp attach_span(span) when is_tuple(span) and elem(span, 0) == :span_ctx do
      OpenTelemetry.Ctx.get_current()
      |> OpenTelemetry.Tracer.set_current_span(span)
      |> OpenTelemetry.Ctx.attach()
    end

    defp attach_span(_span), do: nil

    # The agent span also carries the session in the context, which follows the
    # turn into the sandbox and on to any agent it calls.
    defp attach_span(span, session) do
      ctx = OpenTelemetry.Ctx.set_value(OpenTelemetry.Ctx.get_current(), @session_key, session)

      ctx =
        if is_tuple(span) and tuple_size(span) > 0 and elem(span, 0) == :span_ctx,
          do: OpenTelemetry.Tracer.set_current_span(ctx, span),
          else: ctx

      OpenTelemetry.Ctx.attach(ctx)
    end

    defp inherited_session, do: OpenTelemetry.Ctx.get_value(@session_key, nil)

    defp detach_span(nil), do: :ok
    defp detach_span(token), do: OpenTelemetry.Ctx.detach(token)

    defp current_span?, do: OpenTelemetry.Span.is_valid(OpenTelemetry.Tracer.current_span_ctx())
  else
    defp attach_span(_span), do: nil
    defp attach_span(_span, _session), do: nil
    defp inherited_session, do: nil
    defp detach_span(_token), do: :ok
    defp current_span?, do: false
  end
end
