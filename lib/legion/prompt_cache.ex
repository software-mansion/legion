defmodule Legion.PromptCache do
  @moduledoc false

  # Caching pays only while every request repeats the previous one's messages
  # byte for byte and appends to them: the executor and AgentServer must never
  # rewrite earlier messages or put per-request values in the system prompt.
  #
  # OpenAI, Gemini and Amazon Nova cache on their own. Claude, wherever it is
  # hosted, caches only up to an explicit breakpoint.

  alias ReqLLM.Message.ContentPart

  @breakpoint %{cache_control: %{type: "ephemeral"}}

  # The ReqLLM options that place breakpoints themselves.
  @breakpoint_options ~w(anthropic_prompt_cache anthropic_prompt_cache_ttl anthropic_cache_messages
                         prompt_cache prompt_cache_ttl cache_messages)

  @doc """
  The copy of `messages` to send to `model`: with cache breakpoints on the
  system message, which caches tools and system prompt, and on the last
  message, which the next request in the turn reads back. Unchanged when the
  model caches on its own, when a message already carries `cache_control`, or
  when the model tuple's `provider_options` or
  `config :req_llm, <provider>, provider_options:` set an option that places
  breakpoints.
  """
  def mark(messages, model) do
    with {provider, model_id} <- provider_and_model_id(model),
         true <- breakpoints?(provider, model_id),
         false <- configured?(model, provider),
         false <- Enum.any?(messages, &cache_control?/1) do
      mark_ends(messages)
    else
      _no_breakpoints -> messages
    end
  end

  defp mark_ends([%{role: "system"} = system | rest]),
    do: [mark_message(system) | mark_last(rest)]

  defp mark_ends(messages), do: mark_last(messages)

  defp mark_last([]), do: []
  defp mark_last(messages), do: List.update_at(messages, -1, &mark_message/1)

  defp mark_message(%{content: content} = message) when is_binary(content),
    do: %{message | content: [ContentPart.text(content, @breakpoint)]}

  defp mark_message(%{content: [_ | _] = parts} = message),
    do: %{message | content: List.update_at(parts, -1, &mark_part/1)}

  defp mark_message(message), do: message

  defp mark_part(%ContentPart{metadata: metadata} = part),
    do: %{part | metadata: Map.merge(metadata || %{}, @breakpoint)}

  defp mark_part(part), do: part

  # The caller placed breakpoints of its own. Legion's could push the count
  # past Anthropic's four, or put a 5-minute one before a 1-hour one, which
  # Anthropic and Bedrock reject.
  defp cache_control?(%{content: parts}) when is_list(parts) do
    Enum.any?(parts, fn
      %ContentPart{metadata: %{} = metadata} ->
        Map.has_key?(metadata, :cache_control) or Map.has_key?(metadata, "cache_control")

      _part ->
        false
    end)
  end

  defp cache_control?(_message), do: false

  # The model ids ReqLLM sends through its Anthropic or Converse encoders,
  # which turn the metadata into `cache_control` or a `cachePoint`. Other
  # encoders forward `cache_control` verbatim to APIs that don't know it.
  defp breakpoints?(:anthropic, _model_id), do: true
  defp breakpoints?(:google_vertex, model_id), do: String.starts_with?(model_id, "claude-")
  defp breakpoints?(:azure, model_id), do: String.starts_with?(model_id, "claude")
  defp breakpoints?(:openrouter, model_id), do: String.starts_with?(model_id, "anthropic/")

  # Bedrock fails the request when the model can't cache, as Claude 3 Haiku
  # can't. The catalog leaves a cache-read price off such models. Nova gets
  # no breakpoints: its explicit cache stops at 20K tokens, which the last
  # message of a long conversation passes.
  defp breakpoints?(:amazon_bedrock, model_id) do
    String.contains?(model_id, "anthropic.claude") and
      match?(
        {:ok, %{cost: %{cache_read: price}}} when is_number(price),
        LLMDB.model(:amazon_bedrock, model_id)
      )
  end

  defp breakpoints?(_provider, _model_id), do: false

  defp configured?(model, provider) do
    model
    |> tuple_provider_options()
    |> configured_keys(provider)
    |> Kernel.++(app_config_keys(provider))
    |> Enum.any?(&(to_string(&1) in @breakpoint_options))
  end

  defp tuple_provider_options({_provider, _model_id, options}) do
    if keyword_list?(options), do: options[:provider_options]
  end

  defp tuple_provider_options(_model), do: nil

  defp app_config_keys(provider) do
    config = Application.get_env(:req_llm, provider, [])
    if keyword_list?(config), do: configured_keys(config[:provider_options], provider), else: []
  end

  # Flat keys and those under the provider's namespace, in either container
  # shape ReqLLM accepts.
  defp configured_keys(provider_options, provider) do
    entries = entries(provider_options)

    namespace =
      Enum.find_value(entries, fn {key, value} ->
        if key in [provider, Atom.to_string(provider)], do: value
      end)

    for {key, _value} <- entries ++ entries(namespace),
        is_atom(key) or is_binary(key),
        do: key
  end

  defp entries(container) when is_map(container), do: Map.to_list(container)

  defp entries(container) when is_list(container),
    do: if(Keyword.keyword?(container), do: container, else: [])

  defp entries(_container), do: []

  defp keyword_list?(value), do: is_list(value) and Keyword.keyword?(value)

  # Parsed as `ReqLLM.model/1` parses a spec, without its catalog lookup,
  # which warns about every model missing from the catalog.
  defp provider_and_model_id({provider, model_id, _options}), do: parse({provider, model_id})

  defp provider_and_model_id({provider, options}) when is_list(options),
    do: parse({provider, options[:id] || options[:model]})

  defp provider_and_model_id(%{provider: provider} = model),
    do: parse({provider, Map.get(model, :id) || Map.get(model, :model)})

  defp provider_and_model_id(spec), do: parse(spec)

  defp parse(spec) when is_binary(spec), do: parsed(LLMDB.parse(spec))

  defp parse({provider, model_id} = spec)
       when (is_atom(provider) or is_binary(provider)) and is_binary(model_id),
       do: parsed(LLMDB.parse(spec))

  defp parse(_spec), do: nil

  defp parsed({:ok, provider_and_model_id}), do: provider_and_model_id
  defp parsed({:error, _reason}), do: nil
end
