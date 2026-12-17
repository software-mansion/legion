if Code.ensure_loaded?(Kettlecorn) do
  defmodule Legion.Sandbox.Kettlecorn do
    @moduledoc """
    Experimental. Evaluates Elixir in [Kettlecorn](https://hexdocs.pm/kettlecorn):
    OTP and Elixir compiled to WebAssembly, run by Wasmtime in a separate OS
    process.

    Unlike `Legion.Sandbox.Elixir`, nothing checks the code before it runs.
    The boundary is the WebAssembly VM, which has no network, no OS processes,
    no native code and a read-only private file system. Generated code gets the
    whole language, `defmodule` and `spawn` included, and the tool calls this
    module bridges out are its only way to reach the host. Kettlecorn itself is
    young and turns on an unfinished Wasmtime feature, so read its warnings
    before relying on that boundary.

    Needs the optional `{:kettlecorn, "~> 0.5"}` dependency, Elixir 1.20 or
    later, and the native runtime from `mix kettlecorn.install` on Linux
    (x86_64, ARM64) or Apple silicon.

    - **Fresh VM per execution** - every execution boots its own VM and stops
      it afterwards, so nothing but variables carries over and no two
      executions share a VM.
    - **Tools** - each tool module is defined in the VM under its own name and
      aliased to its short name, so code calls `ShortName.fun(...)` as in
      `Legion.Sandbox.Elixir`. A call runs the tool on the host, in the
      evaluating process, and sends the result back. Arguments arrive with
      structs flattened to maps, atoms the host doesn't know as strings, and
      module names the agent doesn't list as strings. Functions, pids,
      references and ports in a result arrive as `nil`.
    - **Bindings** - the VM encodes every variable, functions included, and
      returns them with their names. The host stores the bytes without
      decoding them and hands them to the next execution's VM.
    - **Limits** - executions run through `Legion.Sandbox.Runner`, which stops
      the VM with the evaluating process. `:max_heap` also caps the VM's
      linear memory, `:max_reductions` also caps the code's reductions in
      the VM, and the timeout also caps the VM's lifetime. `:max_tool_calls`
      (default: `1_000`) caps tool calls. `:priority` covers only the
      evaluating process on the host, since the VM runs in its own OS
      process.
    """

    @behaviour Legion.Sandbox

    alias Kettlecorn.ETF
    alias Kettlecorn.Opaque
    alias Kettlecorn.Pid
    alias Kettlecorn.Runtime
    alias Kettlecorn.Struct, as: GuestStruct
    alias Legion.Sandbox.Lua
    alias Legion.Sandbox.Runner
    alias Legion.Tool

    require EEx

    EEx.function_from_file(:defp, :constraints, Path.join(__DIR__, "kettlecorn/constraints.eex"))

    @guest_path Path.join(__DIR__, "kettlecorn/guest.exs")
    @external_resource @guest_path
    @guest_source File.read!(@guest_path)

    # Defined only inside the VM, by guest.exs.
    @guest Legion.Sandbox.Kettlecorn.Guest
    @tool_call "legion_tool"

    @setup ~S"""
    Code.compile_string(legion_setup, "legion_setup")
    :ok
    """

    @run "Legion.Sandbox.Kettlecorn.Guest.run(legion_code, legion_bindings, legion_aliases)"

    @impl Legion.Sandbox
    def check(code, _tools) when is_binary(code), do: :ok
    def check(code, _tools), do: {:error, "code must be a binary, got: #{inspect(code)}"}

    @impl Legion.Sandbox
    def binding_names({names, _encoded}) when is_list(names), do: names
    def binding_names(_bindings), do: []

    @impl Legion.Sandbox
    def prompt_info do
      language =
        case Runtime.find([]) do
          {:ok, %Runtime{manifest: %{elixir: version}}} -> "Elixir #{version}"
          {:error, _reason} -> "Elixir"
        end

      %{
        language: language,
        constraints: constraints(),
        tool_usage:
          "Each tool below is a module aliased to its short name in the sandbox - call it as `ShortName.fun(...)`. The call runs the tool outside the sandbox and returns its result."
      }
    end

    @doc """
    Evaluates Elixir `code` in a fresh Kettlecorn VM.

    `timeout_ms` bounds the whole execution, VM boot included (`:infinity`
    to disable). `tools` are the modules the code may name; the `Legion.Tool`
    ones among them expose their functions. `limits` are those of
    `Legion.Sandbox.Runner.run/3` plus `:max_tool_calls`.

    Returns `{:ok, {value, bindings}}`, where `value` is the last
    expression's value and `bindings` holds the variables for the next call,
    or `{:error, reason}`.
    """
    @impl Legion.Sandbox
    def execute(code, timeout_ms, tools \\ [], bindings \\ [], limits \\ [])
        when is_binary(code) and is_list(tools) do
      vm_options =
        [filesystem: :read_only] ++
          max_memory(Keyword.get(limits, :max_heap, Runner.default_max_heap())) ++
          deadlines(timeout_ms)

      run = %{
        tools:
          Map.new(
            for tool <- tools, elixir_module?(tool), do: {tool, Tool.callable_functions(tool)}
          ),
        max_tool_calls: Keyword.get(limits, :max_tool_calls, Lua.default_max_tool_calls()),
        max_reductions: Keyword.get(limits, :max_reductions, :infinity)
      }

      Runner.run(fn -> eval(code, bindings, vm_options, run) end, timeout_ms, limits)
    end

    defp max_memory(:infinity), do: []
    defp max_memory(bytes), do: [max_memory: bytes]

    defp deadlines(:infinity), do: []

    defp deadlines(timeout_ms),
      do: [max_lifetime: max(timeout_ms, 1), boot_timeout: max(timeout_ms, 1)]

    # Runs in the evaluating process, which owns the VM and answers its tool
    # calls. The VM stops when this process exits, right after the Runner has
    # the result or when the Runner kills it, so stopping stays off the clock.
    defp eval(code, bindings, vm_options, run) do
      with {:ok, vm} <- start(vm_options),
           :ok <- setup(vm, run.tools) do
        binding = %{
          "legion_code" => code,
          "legion_bindings" => encoded_bindings(bindings),
          "legion_aliases" => aliases(run.tools)
        }

        task =
          Task.async(fn ->
            Kettlecorn.eval(vm, @run,
              binding: binding,
              timeout: :infinity,
              max_reductions: run.max_reductions
            )
          end)

        vm |> serve(task, run) |> result()
      end
    end

    defp start(vm_options) do
      case Kettlecorn.start([owner: self(), stop_with: self()] ++ vm_options) do
        {:ok, vm} -> {:ok, vm}
        {:error, reason} -> {:error, "the Kettlecorn VM did not start: #{inspect(reason)}"}
      end
    rescue
      # A missing or mismatched runtime raises instead of returning an error.
      error in ArgumentError ->
        {:error, "the Kettlecorn VM did not start: #{Exception.message(error)}"}
    end

    # Compiling the guest and the tool modules costs millions of reductions,
    # so it runs as its own evaluation, outside the code's `:max_reductions`.
    defp setup(vm, tools) do
      binding = %{"legion_setup" => @guest_source <> tool_modules(tools)}

      case Kettlecorn.eval(vm, @setup, binding: binding, timeout: :infinity) do
        {:ok, %{"value" => :ok}} -> :ok
        other -> result(other)
      end
    end

    defp encoded_bindings({names, encoded}) when is_list(names) and is_binary(encoded),
      do: encoded

    defp encoded_bindings(_bindings), do: ""

    defp aliases(tools) do
      for {tool, _functions} <- tools,
          do: {List.last(Module.split(tool)), Atom.to_string(tool)}
    end

    # Each tool's functions, defined in the VM to call out through the guest.
    defp tool_modules(tools) do
      tools
      |> Enum.reject(fn {_tool, functions} -> functions == %{} end)
      |> Enum.map_join("\n", fn {tool, functions} ->
        definitions =
          for {name, arities} <- functions, arity <- arities do
            args = Macro.generate_arguments(arity, __MODULE__)

            quote do
              def unquote(name)(unquote_splicing(args)) do
                unquote(@guest).call(__MODULE__, unquote(name), unquote(args))
              end
            end
          end

        Macro.to_string(
          quote do
            defmodule unquote(tool) do
              (unquote_splicing(definitions))
            end
          end
        )
      end)
    end

    # Tools run here, in the evaluating process, so they see what the Lua
    # bridge gives them: the caller's `$callers`, Vault and OpenTelemetry
    # context, and the Runner's limits.
    defp serve(vm, task, run) do
      receive do
        {:kettlecorn, ^vm, {:host_call, reply_to, @tool_call, request}} ->
          reply(vm, reply_to, call_tool(request, run))
          Kettlecorn.acknowledge(vm)
          serve(vm, task, run)

        {:kettlecorn, ^vm, {:host_call, reply_to, _name, _request}} ->
          Kettlecorn.reply(vm, reply_to, {:error, "no host handler"})
          Kettlecorn.acknowledge(vm)
          serve(vm, task, run)

        # The eval call itself reports the VM going down.
        {:kettlecorn, ^vm, {:stopped, _stats}} ->
          serve(vm, task, run)

        {:kettlecorn, ^vm, _event} ->
          Kettlecorn.acknowledge(vm)
          serve(vm, task, run)

        {ref, reply} when ref == task.ref ->
          Process.demonitor(ref, [:flush])
          reply
      end
    end

    defp call_tool(%{"module" => tool, "function" => name, "args" => args}, run)
         when is_atom(tool) and is_atom(name) and is_list(args) do
      arities = run.tools |> Map.get(tool, %{}) |> Map.get(name, [])

      with :ok <- check_arity(length(args), arities),
           :ok <- Runner.count_tool_call(run.max_tool_calls) do
        result = apply(tool, name, Enum.map(args, &from_guest(&1, run.tools)))
        {:ok, :erlang.term_to_binary(to_guest(result))}
      else
        {:error, message} -> {:error, "#{inspect(tool)}.#{name}: #{message}"}
      end
    rescue
      error -> {:error, "#{inspect(tool)}.#{name}: #{Exception.message(error)}"}
    catch
      kind, reason ->
        {:error, "#{inspect(tool)}.#{name}: #{Exception.format_banner(kind, reason)}"}
    end

    defp call_tool(request, _run), do: {:error, "malformed tool call: #{inspect(request)}"}

    # Kettlecorn raises on a reply over its 64 MiB frame limit.
    defp reply(vm, reply_to, answer) do
      Kettlecorn.reply(vm, reply_to, answer)
    rescue
      error in ArgumentError ->
        Kettlecorn.reply(
          vm,
          reply_to,
          {:error, "the tool result can't enter the sandbox: #{Exception.message(error)}"}
        )
    end

    defp check_arity(arity, arities) do
      if arity in arities, do: :ok, else: {:error, "no tool function takes #{arity} argument(s)"}
    end

    # Guest values -> what a tool may receive. `Kettlecorn.ETF` already decoded
    # them without building host structs, pids or atoms; this flattens the
    # placeholders it left: struct fields into maps, unknown atoms into their
    # names, guest pids and references into nil. Elixir module names the agent
    # doesn't list become strings. Erlang module names look like any other
    # atom and stay atoms.
    defp from_guest(%placeholder{}, _tools) when placeholder in [Pid, Opaque], do: nil
    defp from_guest(%GuestStruct{fields: fields}, tools), do: from_guest(fields, tools)
    defp from_guest({:unknown_atom, name}, _tools) when is_binary(name), do: name

    defp from_guest(atom, tools) when is_atom(atom) do
      if elixir_module?(atom) and not Map.has_key?(tools, atom), do: inspect(atom), else: atom
    end

    defp from_guest([head | tail], tools), do: [from_guest(head, tools) | from_guest(tail, tools)]

    defp from_guest(tuple, tools) when is_tuple(tuple),
      do: tuple |> Tuple.to_list() |> Enum.map(&from_guest(&1, tools)) |> List.to_tuple()

    defp from_guest(map, tools) when is_map(map),
      do: Map.new(map, fn {key, value} -> {from_guest(key, tools), from_guest(value, tools)} end)

    defp from_guest(other, _tools), do: other

    # Host values -> what the guest decodes. A function would carry whatever
    # its closure captured, and pids, references and ports mean nothing in the
    # VM, so they cross as nil.
    defp to_guest(value)
         when is_function(value) or is_pid(value) or is_reference(value) or is_port(value),
         do: nil

    defp to_guest([head | tail]), do: [to_guest(head) | to_guest(tail)]

    defp to_guest(tuple) when is_tuple(tuple),
      do: tuple |> Tuple.to_list() |> Enum.map(&to_guest/1) |> List.to_tuple()

    defp to_guest(map) when is_map(map),
      do:
        :maps.fold(fn key, item, acc -> Map.put(acc, to_guest(key), to_guest(item)) end, %{}, map)

    defp to_guest(other), do: other

    # The code runs in the guest's evaluation process, where it can send a
    # reply in the evaluator's place, so nothing here trusts the reply's shape.
    defp result(
           {:ok,
            %{"value" => {:ok, %{"value" => value, "names" => names, "bindings" => encoded}}}} =
             reply
         )
         when is_binary(value) and is_list(names) and is_binary(encoded) do
      with true <- valid_names?(names),
           {:ok, value} <- ETF.decode(value) do
        {:ok, {value, {names, encoded}}}
      else
        false -> unexpected(reply)
        {:error, reason} -> {:error, "the result could not leave the sandbox: #{inspect(reason)}"}
      end
    end

    defp result({:ok, %{"value" => {:error, message}}}) when is_binary(message),
      do: {:error, message}

    defp result({:error, %{"kind" => "reductions", "reductions" => reductions}})
         when is_integer(reductions),
         do:
           {:error,
            Runner.limit_error(
              "reduction (CPU) limit after ~#{reductions} reductions and was killed"
            )}

    defp result({:error, %{"message" => message}}) when is_binary(message), do: {:error, message}

    defp result({:error, {:vm_down, reason}}),
      do: {:error, "the sandbox VM stopped: #{inspect(reason)}"}

    defp result(other), do: unexpected(other)

    # The names reach the model's messages, which must encode as JSON.
    defp valid_names?([name | rest]) when is_binary(name),
      do: String.valid?(name) and valid_names?(rest)

    defp valid_names?([]), do: true
    defp valid_names?(_names), do: false

    defp unexpected(reply),
      do: {:error, "unexpected reply from the sandbox VM: #{inspect(reply, limit: 50)}"}

    defp elixir_module?(module), do: String.starts_with?(Atom.to_string(module), "Elixir.")
  end
end
