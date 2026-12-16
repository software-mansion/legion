defmodule Legion.Test.Support.HangingTool do
  @moduledoc "A tool that tells the test which process runs it, then never returns."
  use Legion.Tool

  def description, do: "HangingTool - hangs."

  def hang do
    send(Vault.get(:test_pid), {:tool_process, self()})
    Process.sleep(:infinity)
  end
end
