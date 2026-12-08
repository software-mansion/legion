defmodule Legion.Executor do
  @moduledoc """
  Drives the LLM thinking loop for a single agent turn.

  Given a complete message history, calls the LLM, parses its response, runs
  sandboxed code if needed, and recurses until the LLM signals completion.

  Returns the final result and updated message history so the caller can persist
  context across turns.
  """

  require Legion.Cancellation, as: Cancellation

  alias Legion.{Eval, OpenTelemetry, Telemetry}
  alias Legion.Sandbox.Runner

  @default_config %{
    model: "openai:gpt-5.6-luna",
    max_iterations: 10,
    max_retries: 3,
    sandbox: Legion.Sandbox.Lua,
    sandbox_timeout: 60_000,
    sandbox_max_heap: Runner.default_max_heap(),
    sandbox_max_reductions: :infinity,
    sandbox_priority: :low,
    eval_guard: nil,
    binding_scope: :turn,
    max_message_length: 40_000,
    max_bindings_bytes: 10_000_000,
    max_sub_agents: 10,
    sub_agent_idle_timeout: :timer.minutes(30)
  }

  @doc false
  def default_config, do: @default_config

  @message_roles %{
    system: "system",
    user: "user",
    assistant: "assistant",
    eval_result: "user",
    error: "user"
  }

  # The `:error` message that ends a turn `Legion.cancel/2` cut off. Without
  # it the conversation could end on the user's message, which
  # `Legion.resume/2` would run again.
  @request_cancelled "This request was cancelled before it finished. " <>
                       "Do not continue it unless you are asked again."
  @code_cancelled "The code above was stopped before it finished, because the request was " <>
                    "cancelled. What it already did stands; its variables were discarded " <>
                    "and do not exist. Do not run it again unless you are asked."

  @doc """
  Builds a conversation message stamped with its `:type` and creation time
  (`:at`, milliseconds). The extra keys ride along into persisted state so
  consumers (e.g. LegionWeb) can classify messages without parsing content;
  ReqLLM ignores them.
  """
  def message(type, content) do
    %{
      role: Map.fetch!(@message_roles, type),
      type: type,
      content: content,
      at: System.system_time(:millisecond)
    }
  end

  @action_descriptions %{
    "eval_and_continue" =>
      "Execute code and continue the turn. Use when you need the result before deciding the next step.",
    "eval_and_complete" =>
      "Finish the turn with the code's result. Use when the final answer comes from executing code.",
    "return" =>
      "Finish the turn with a result and no code execution. Only use when the task is fully done - not to report in-progress work, ask the user something, or bail out of execution errors (fix the code and re-run instead). The result is a final answer, not a chat message: never return a status like \"starting\" or \"working on it\" - do the work first.",
    "done" =>
      "Finish the turn with no result to return. This ends your run - nothing executes after it, so only use it when everything you were asked to do is fully done. Never announce upcoming work and then pick this action; do the work first (eval_and_continue)."
  }

  defp action_schema(agent_module, config) do
    types = agent_module.action_types()
    language = config.sandbox.prompt_info().language

    description =
      types
      |> Enum.map_join("\n", fn t -> "- \"#{t}\": #{action_description(t, agent_module)}" end)

    %{
      "type" => "object",
      "required" => ["action", "code", "result"],
      "additionalProperties" => false,
      "properties" => %{
        "action" => %{
          "type" => "string",
          "enum" => types,
          "description" => "The action to take:\n" <> description
        },
        "code" => %{
          "type" => "string",
          "description" =>
            "#{language} code to execute. Required for eval_* actions. Empty string otherwise."
        },
        "result" => enforce_no_additional_properties(agent_module.output_schema())
      }
    }
  end

  defp action_description("return", agent_module) do
    if plain_text_output?(agent_module) do
      "Finish the turn with your final answer and no code execution. The result is plain text shown to the user - never wrap it in JSON. " <>
        "Only use when the task is fully done - not to report in-progress work, ask the user something, or bail out of execution errors (fix the code and re-run instead). " <>
        "The result is a final answer, not a chat message: never return a status like \"starting\" or \"working on it\" - do the work first."
    else
      Map.fetch!(@action_descriptions, "return")
    end
  end

  defp action_description(type, _agent_module), do: Map.fetch!(@action_descriptions, type)

  defp plain_text_output?(agent_module),
    do: match?(%{"type" => "string"}, agent_module.output_schema())

  # OpenAI strict mode requires `additionalProperties: false` on every object
  # in the schema tree. Inject it recursively so users don't have to.
  defp enforce_no_additional_properties(%{"type" => "object", "properties" => props} = schema) do
    props = Map.new(props, fn {k, v} -> {k, enforce_no_additional_properties(v)} end)

    schema
    |> Map.put("properties", props)
    |> Map.put("additionalProperties", false)
  end

  defp enforce_no_additional_properties(%{"type" => "array", "items" => items} = schema) do
    Map.put(schema, "items", enforce_no_additional_properties(items))
  end

  defp enforce_no_additional_properties(schema), do: schema

  @doc """
  Runs the LLM loop against the given message history.

  `messages` must already include the system prompt and the current user message.
  `bindings` seeds the code-evaluation binding. `executor_state` resumes a step
  checkpoint when present: `:awaiting_llm` continues from its saved iteration
  and retry counters, while `:completing` finishes without another LLM request.
  Pass `:nonexistent` (the default) to start a new loop. `:turn_usage` is the turn's combined
  usage: one map per LLM request, in order, holding the tokens the response reported and
  `"evals" => 1` when the request's action asked to run code, even code the eval guard refused
  or a cancel stopped before it started. Each map's `"message_index"` is the position in the
  returned `messages` of the assistant message it produced, or `nil` when the response had no
  usable object or a cancel dropped its message before its code started.

  Returns `{:ok, result, messages, bindings, turn_usage}` or
  `{:cancel, reason, messages, bindings, turn_usage}`. A turn `Legion.cancel/2` cut off
  returns `{:cancel, :cancelled, ...}` with the steps it finished, the assistant message
  whose code it stopped if that code had started, and an `:error` message telling the model what
  the cut left behind; an LLM request it cut off adds a usage map with `"estimated" => true`,
  `"message_index" => nil` and an input estimate as `"input_tokens"` and `"total_tokens"`.
  """
  def run(agent_module, messages, config, bindings \\ [], executor_state \\ :nonexistent) do
    config = Map.merge(@default_config, config)

    case executor_state do
      :nonexistent ->
        loop(agent_module, messages, config, 0, 0, bindings, [])

      %{phase: :awaiting_llm, iteration: i, retries: r} ->
        loop(agent_module, messages, config, i, r, bindings, [])

      %{phase: :completing, iteration: _i, retries: _r} ->
        {:ok, nil, messages, bindings, []}
    end
  end

  defp loop(agent_module, messages, config, iteration, retries, bindings, turn_usage) do
    if iteration >= config.max_iterations do
      {:cancel, :reached_max_iterations, messages, bindings, turn_usage}
    else
      Telemetry.span(
        [:legion, :iteration],
        %{agent: agent_module, iteration: iteration},
        fn ->
          iterate(agent_module, messages, config, iteration, retries, bindings, turn_usage)
        end
      )
    end
  end

  defp iterate(agent_module, messages, config, iteration, retries, bindings, turn_usage) do
    # credo:disable-for-next-line
    llm_result =
      try do
        call_llm(agent_module, messages, config, iteration, turn_usage)
      rescue
        error -> {:error, error, turn_usage}
      catch
        :throw, signal when Cancellation.signal?(signal) ->
          {:cancelled, turn_usage ++ [estimated_usage(messages)]}
      end

    case llm_result do
      {:cancelled, turn_usage} ->
        messages = messages ++ [message(:error, @request_cancelled)]
        result = {:cancel, :cancelled, messages, bindings, turn_usage}
        {result, iteration_stop(nil, result)}

      {:ok, action, messages, turn_usage} ->
        case validate_action_type(agent_module, action) do
          :ok ->
            result =
              handle_action(
                agent_module,
                messages,
                config,
                action,
                iteration,
                retries,
                bindings,
                turn_usage
              )

            {result, iteration_stop(action["action"], result)}

          {:error, reason} ->
            result =
              handle_execution_error(
                agent_module,
                messages,
                config,
                reason,
                iteration,
                retries,
                bindings,
                turn_usage
              )

            {result, iteration_stop(nil, result)}
        end

      {:error, reason, turn_usage} ->
        result =
          handle_execution_error(
            agent_module,
            messages,
            config,
            reason,
            iteration,
            retries,
            bindings,
            turn_usage
          )

        {result, iteration_stop(nil, result)}
    end
  end

  defp iteration_stop(action, {:cancel, :cancelled, _messages, _bindings, _turn_usage}),
    do: %{action: action, status: :cancel}

  defp iteration_stop(action, _result), do: %{action: action}

  defp call_llm(agent_module, messages, config, iteration, turn_usage) do
    message_count = length(messages)

    Telemetry.span(
      [:legion, :llm, :request],
      %{
        agent: agent_module,
        model: config.model,
        message_count: message_count,
        iteration: iteration
      },
      fn ->
        case request_action(agent_module, messages, config) do
          {:ok, response} ->
            handle_llm_response(response, messages, message_count, turn_usage)

          {:error, reason} ->
            {{:error, "LLM request failed: #{inspect(reason)}", turn_usage}, %{error: reason}}
        end
      end,
      %{error: :cancelled}
    )
  end

  defp request_action(agent_module, messages, config) do
    schema = action_schema(agent_module, config)
    telemetry = telemetry_opts()

    Cancellation.run(fn ->
      ReqLLM.generate_object(config.model, messages, schema, telemetry: telemetry)
    end)
  end

  # A request a cancel cut off reports no usage, though the provider may bill
  # its input: estimated at four bytes a token, so `:max_tokens` counts it.
  defp estimated_usage(messages) do
    tokens = div(Enum.sum_by(messages, &content_bytes(&1[:content])) + 3, 4)

    %{
      "at" => System.system_time(:millisecond),
      "input_tokens" => tokens,
      "total_tokens" => tokens,
      "message_index" => nil,
      "estimated" => true
    }
  end

  defp content_bytes(content) when is_binary(content), do: byte_size(content)
  defp content_bytes(parts) when is_list(parts), do: Enum.sum_by(parts, &part_bytes/1)
  defp content_bytes(_content), do: 0

  defp part_bytes(%{text: text}) when is_binary(text), do: byte_size(text)
  defp part_bytes(_part), do: 0

  @doc false
  # The `:telemetry` option for Legion's ReqLLM calls. A per-call option
  # replaces `config :req_llm, telemetry:` in ReqLLM, so the app config is
  # merged in rather than overridden.
  def telemetry_opts do
    env =
      case Application.get_env(:req_llm, :telemetry, []) do
        env when is_map(env) -> env
        env when is_list(env) -> if Keyword.keyword?(env), do: env, else: []
        _other -> []
      end

    opts =
      case Vault.get(:agent_id) do
        nil -> env
        agent_id when is_map(env) -> Map.put(env, :conversation_id, agent_id)
        agent_id -> Keyword.put(env, :conversation_id, agent_id)
      end

    if OpenTelemetry.req_llm_content?(), do: raw_payloads(opts), else: opts
  end

  # ReqLLM only maps message content onto `chat` spans when payloads are raw.
  # A `:payloads` the host configured is kept.
  defp raw_payloads(opts) when is_list(opts), do: Keyword.put_new(opts, :payloads, :raw)

  defp raw_payloads(opts) when is_map(opts) and not is_map_key(opts, "payloads"),
    do: Map.put_new(opts, :payloads, :raw)

  defp raw_payloads(opts), do: opts

  defp handle_llm_response(response, messages, message_count, turn_usage) do
    usage =
      (response.usage || %{})
      |> normalize_usage()
      |> Map.put("at", System.system_time(:millisecond))

    case extract_object(response) do
      {:ok, action} when is_map(action) ->
        usage = Map.put(usage, "message_index", message_count)
        messages = messages ++ [message(:assistant, Jason.encode!(action))]
        {{:ok, action, messages, turn_usage ++ [usage]}, %{object: action, usage: usage}}

      {:error, reason} ->
        # No message stored for this request: its slot goes to the retry
        # prompt, or stays empty when retries run out.
        usage = Map.put(usage, "message_index", nil)

        {{:error, "LLM response object invalid: #{inspect(reason)}", turn_usage ++ [usage]},
         %{error: reason, usage: usage}}
    end
  end

  defp normalize_usage(usage) when is_map(usage) do
    Map.new(usage, fn {key, value} ->
      {normalize_usage_key(key), normalize_usage(value)}
    end)
  end

  defp normalize_usage(usage) when is_list(usage), do: Enum.map(usage, &normalize_usage/1)
  defp normalize_usage(usage), do: usage

  defp normalize_usage_key(key) when is_atom(key), do: Atom.to_string(key)
  defp normalize_usage_key(key), do: key

  defp checkpoint!(config, messages, bindings, executor_state, turn_usage) do
    case config[:checkpoint] do
      nil ->
        :ok

      callback ->
        try do
          :ok =
            callback.(%{
              messages: messages,
              bindings: bindings,
              executor_state: executor_state,
              turn_usage: turn_usage
            })
        rescue
          error -> exit({:checkpoint_persistence_failed, error})
        end
    end
  end

  defp handle_action(
         _agent,
         messages,
         _config,
         %{"action" => "return", "result" => result},
         _i,
         _r,
         bindings,
         turn_usage
       ),
       do: {:ok, result, messages, bindings, turn_usage}

  defp handle_action(
         _agent,
         messages,
         _config,
         %{"action" => "done"},
         _i,
         _r,
         bindings,
         turn_usage
       ),
       do: {:ok, nil, messages, bindings, turn_usage}

  defp handle_action(
         agent,
         messages,
         config,
         %{"action" => eval, "code" => code},
         i,
         retries,
         bindings,
         turn_usage
       )
       when eval in ["eval_and_continue", "eval_and_complete"] and code != "" do
    # Tools that must see the answer come back to the model (e.g. HumanTool)
    # read this to reject running under a turn-ending action.
    Vault.unsafe_put(:current_action, eval)

    # Flags the request whose action ran code: this is what `:max_evals`
    # counts. Set before the run so a failed evaluation counts too.
    turn_usage = List.update_at(turn_usage, -1, &Map.put(&1, "evals", 1))

    case run_code(agent, code, config, bindings) do
      # Nothing ran, so the step goes as if its LLM request had been cut off;
      # that request still counts, pointing at no message.
      :cancelled_before_start ->
        turn_usage = List.update_at(turn_usage, -1, &Map.put(&1, "message_index", nil))
        messages = List.delete_at(messages, -1) ++ [message(:error, @request_cancelled)]
        {:cancel, :cancelled, messages, bindings, turn_usage}

      :cancelled ->
        messages = messages ++ [message(:error, @code_cancelled)]
        {:cancel, :cancelled, messages, bindings, turn_usage}

      {:ok, {result, new_bindings}} ->
        new_bindings = if config.binding_scope == :iteration, do: [], else: new_bindings

        messages =
          messages ++ [message(:eval_result, Eval.format_result(result, new_bindings, config))]

        executor_state =
          if eval == "eval_and_continue" do
            %{phase: :awaiting_llm, iteration: i + 1, retries: 0}
          else
            %{phase: :completing, iteration: i, retries: 0}
          end

        checkpoint!(config, messages, new_bindings, executor_state, turn_usage)

        if eval == "eval_and_continue",
          do: loop(agent, messages, config, i + 1, 0, new_bindings, turn_usage),
          else: {:ok, result, messages, new_bindings, turn_usage}

      {:error, error} ->
        handle_execution_error(agent, messages, config, error, i, retries, bindings, turn_usage)
    end
  end

  defp handle_action(agent, messages, config, action, i, retries, bindings, turn_usage),
    do:
      handle_execution_error(
        agent,
        messages,
        config,
        "Unexpected action: #{inspect(action)}",
        i,
        retries,
        bindings,
        turn_usage
      )

  # A custom sandbox's catch-all can swallow the cancel signal once the code
  # started; the cancel holds all the same.
  defp run_code(agent, code, config, bindings) do
    result = Eval.run(agent, code, config, bindings)
    if Cancellation.cancelled?(), do: :cancelled, else: result
  catch
    :throw, signal when Cancellation.unstarted?(signal) -> :cancelled_before_start
    :throw, signal when Cancellation.signal?(signal) -> :cancelled
  end

  defp handle_execution_error(
         agent_module,
         messages,
         config,
         error,
         iteration,
         retries,
         bindings,
         turn_usage
       ) do
    if retries >= config.max_retries do
      {:cancel, :reached_max_retries, messages, bindings, turn_usage}
    else
      error_text = error |> Eval.format_error() |> truncate_content(config[:max_message_length])

      messages =
        messages ++
          [
            message(
              :error,
              "Code execution failed:\n\n#{error_text}\n\nPlease fix the error and try again."
            )
          ]

      next_retries = retries + 1

      checkpoint!(
        config,
        messages,
        bindings,
        %{phase: :awaiting_llm, iteration: iteration, retries: next_retries},
        turn_usage
      )

      loop(agent_module, messages, config, iteration, next_retries, bindings, turn_usage)
    end
  end

  defp validate_action_type(agent_module, %{"action" => action_type}) do
    allowed = agent_module.action_types()

    if action_type in allowed do
      :ok
    else
      {:error,
       "Action #{inspect(action_type)} is not allowed for #{inspect(agent_module)}. " <>
         "Allowed: #{inspect(allowed)}"}
    end
  end

  defp validate_action_type(_agent_module, action) do
    {:error, "Response missing required 'action' field, got: #{inspect(action)}"}
  end

  defp extract_object(%{object: object}) when is_map(object), do: {:ok, object}

  defp extract_object(%{message: %{tool_calls: tool_calls}}) when is_list(tool_calls) do
    case ReqLLM.ToolCall.find_args(tool_calls, "structured_output") do
      args when is_map(args) -> {:ok, args}
      _ -> {:error, "LLM response contained no structured object"}
    end
  end

  defp extract_object(_response), do: {:error, "LLM response contained no structured object"}

  @doc false
  def truncate_content(content, :infinity), do: content

  def truncate_content(content, max)
      when is_binary(content) and is_integer(max) and byte_size(content) > max do
    kept = binary_part(content, 0, character_start(content, max, 3))
    kept <> "\n\n[... truncated #{byte_size(content) - byte_size(kept)} bytes ...]"
  end

  def truncate_content(content, _max), do: content

  # A cut before a UTF-8 continuation byte (0b10xxxxxx) splits a character,
  # and the half left behind is invalid UTF-8 that no JSON encoder takes:
  # step back to the character's first byte, at most three.
  defp character_start(content, cut, steps) when cut > 0 and steps > 0 do
    case :binary.at(content, cut) do
      byte when byte in 0x80..0xBF -> character_start(content, cut - 1, steps - 1)
      _byte -> cut
    end
  end

  defp character_start(_content, cut, _steps), do: cut
end
