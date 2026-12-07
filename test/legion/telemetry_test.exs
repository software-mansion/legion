defmodule Legion.TelemetryTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  describe "handle_event/4" do
    test "logs warning for unknown events instead of crashing" do
      log =
        capture_log([level: :warning], fn ->
          Legion.Telemetry.handle_event(
            [:legion, :unknown, :event],
            %{},
            %{},
            level: :info
          )
        end)

      assert log =~ "unhandled event"
    end

    test "logs a model given as a tuple without its options" do
      model = {:openai, "gpt-5.6-luna", base_url: "https://user:secret@llm.test/v1"}

      log =
        capture_log(fn ->
          Legion.Telemetry.handle_event(
            [:legion, :llm, :request, :start],
            %{},
            %{model: model, message_count: 2},
            level: :info
          )
        end)

      assert log =~ "llm:start openai:gpt-5.6-luna messages=2"
      refute log =~ "secret"
    end

    test "logs a model given as a map without its other fields" do
      model = %{
        provider: :openai,
        model: "gpt-5.6-luna",
        base_url: "https://user:secret@llm.test"
      }

      log =
        capture_log(fn ->
          Legion.Telemetry.handle_event(
            [:legion, :llm, :request, :start],
            %{},
            %{model: model, message_count: 2},
            level: :info
          )
        end)

      assert log =~ "llm:start openai messages=2"
      refute log =~ "secret"
    end
  end

  describe "capture_context/0" do
    # Agents on nodes running an earlier Legion accept only requests without
    # a context, so none is sent when there is nothing to carry.
    test "is nil without an OpenTelemetry context" do
      assert Legion.Telemetry.capture_context() == nil
    end
  end
end
