defmodule Legion.Sandbox.Kettlecorn.Guest do
  @moduledoc false
  # Compiled inside the Kettlecorn VM on every run, never on the host: it
  # evaluates the model's code there and carries its tool calls out.

  @tool_call "legion_tool"
  @stuck_arguments "the arguments hold a function or are too large to leave the sandbox"

  # `bindings` is what the previous run returned, or "" for fresh state. The
  # host never decodes it, so it keeps any value, functions included.
  def run(code, bindings, aliases) do
    binding = restore(bindings)

    aliases =
      for {short_name, module} <- aliases,
          do: {Module.concat([short_name]), String.to_atom(module)}

    env = %{Code.env_for_eval([]) | aliases: aliases}

    {result, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          {value, binding} = Code.eval_string(code, binding, env)
          {:ok, value, binding}
        rescue
          error -> {:error, error}
        catch
          :throw, value -> {:error, {:throw, value}}
          :exit, reason -> {:error, {:exit, reason}}
        end
      end)

    case result do
      {:ok, value, binding} ->
        {:ok,
         %{
           "value" => :erlang.term_to_binary(portable(value)),
           "names" => for({name, _value} <- binding, do: Atom.to_string(name)),
           "bindings" => :erlang.term_to_binary(binding)
         }}

      {:error, %CompileError{}} when diagnostics != [] ->
        {:error, Enum.map_join(diagnostics, "\n", &format_diagnostic/1)}

      {:error, error} when is_exception(error) ->
        {:error, Exception.message(error)}

      {:error, other} ->
        {:error, inspect(other, pretty: true, limit: 50)}
    end
  end

  # The body of every tool function this VM defines.
  def call(module, function, args) do
    request = %{"module" => module, "function" => function, "args" => args}

    case Kettlecorn.Host.call(@tool_call, request, timeout: :infinity) do
      {:ok, result} -> :erlang.binary_to_term(result)
      {:error, message} when is_binary(message) -> raise message
      {:error, :frame_too_large} -> raise "#{inspect(module)}.#{function}: #{@stuck_arguments}"
      {:error, reason} -> raise "#{inspect(module)}.#{function}: #{inspect(reason)}"
    end
  end

  # Code that forged a previous reply can leave bytes that don't decode to a
  # binding; starting fresh beats failing every later run in the scope.
  defp restore(""), do: []

  defp restore(encoded) do
    case :erlang.binary_to_term(encoded) do
      binding when is_list(binding) ->
        for {name, _value} = pair <- binding, is_atom(name), do: pair

      _other ->
        []
    end
  rescue
    _error -> []
  end

  # The host decodes the result strictly and refuses functions, so they cross
  # as their inspected text.
  defp portable(value) when is_function(value), do: inspect(value)
  defp portable([head | tail]), do: [portable(head) | portable(tail)]

  defp portable(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&portable/1) |> List.to_tuple()

  defp portable(map) when is_map(map),
    do: :maps.fold(fn key, item, acc -> Map.put(acc, portable(key), portable(item)) end, %{}, map)

  defp portable(other), do: other

  defp format_diagnostic(%{position: {line, column}, message: message}),
    do: "#{line}:#{column}: #{message}"

  defp format_diagnostic(%{position: line, message: message}) when is_integer(line),
    do: "#{line}: #{message}"

  defp format_diagnostic(%{message: message}), do: "?: #{message}"
end
