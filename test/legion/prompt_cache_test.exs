defmodule Legion.PromptCacheTest do
  # Sync: one test sets `config :req_llm, :anthropic`.
  use ExUnit.Case, async: false

  alias Legion.Executor
  alias Legion.PromptCache
  alias ReqLLM.Message.ContentPart

  @breakpoint %{cache_control: %{type: "ephemeral"}}

  defp conversation(last \\ "eval result") do
    [
      Executor.message(:system, "system prompt"),
      Executor.message(:user, "hello"),
      Executor.message(:assistant, ~s({"action":"eval_and_continue"})),
      Executor.message(:eval_result, last)
    ]
  end

  defp marked?(messages, model), do: PromptCache.mark(messages, model) != messages

  describe "mark/2" do
    test "puts a breakpoint on the system message and the last message" do
      [system, user, assistant, eval_result] = conversation()

      assert PromptCache.mark(conversation(), "anthropic:claude-haiku-4-5") == [
               %{system | content: [ContentPart.text("system prompt", @breakpoint)]},
               user,
               assistant,
               %{eval_result | content: [ContentPart.text("eval result", @breakpoint)]}
             ]
    end

    test "marks the last part of multipart content and keeps its metadata" do
      image = ContentPart.image_url("https://example.com/photo.png", %{detail: "low"})
      messages = conversation([ContentPart.text("look"), image])

      assert [_system, _user, _assistant, %{content: [text, marked_image]}] =
               PromptCache.mark(messages, "anthropic:claude-haiku-4-5")

      assert text == ContentPart.text("look")
      assert marked_image.metadata == Map.merge(%{detail: "low"}, @breakpoint)
    end

    test "marks Claude where it is hosted" do
      for model <- [
            "google_vertex:claude-haiku-4-5@20251001",
            "azure:claude-haiku-4-5",
            "openrouter:anthropic/claude-haiku-4.5",
            "amazon_bedrock:us.anthropic.claude-haiku-4-5-20251001-v1:0"
          ] do
        assert marked?(conversation(), model), model
      end
    end

    test "on Bedrock, marks only models the catalog prices cache reads for" do
      assert marked?(conversation(), "amazon_bedrock:anthropic.claude-haiku-4-5-20251001-v1:0")

      for model <- [
            "amazon_bedrock:anthropic.claude-3-haiku-20240307-v1:0",
            "amazon_bedrock:us.anthropic.claude-3-5-haiku-20241022-v1:0",
            "amazon_bedrock:anthropic.claude-not-in-the-catalog-v1:0"
          ] do
        refute marked?(conversation(), model), model
      end
    end

    test "leaves a conversation that places its own breakpoints unmarked" do
      for metadata <- [
            %{cache_control: %{type: "ephemeral", ttl: "1h"}},
            %{"cache_control" => %{"type" => "ephemeral"}}
          ] do
        messages =
          conversation([ContentPart.text("question"), ContentPart.text("document", metadata)])

        refute marked?(
                 messages ++ [Executor.message(:eval_result, "next")],
                 "anthropic:claude-haiku-4-5"
               )
      end
    end

    test "reads specs the way ReqLLM does" do
      for model <- [
            "google-vertex:claude-haiku-4-5@20251001",
            "amazon-bedrock:us.anthropic.claude-haiku-4-5-20251001-v1:0",
            "claude-haiku-4-5@anthropic",
            {:anthropic, "claude-haiku-4-5", []},
            {:anthropic, id: "claude-haiku-4-5"},
            %{provider: "google-vertex", id: "claude-haiku-4-5@20251001"},
            %{provider: :amazon_bedrock, model: "anthropic.claude-haiku-4-5-20251001-v1:0"}
          ] do
        assert marked?(conversation(), model), inspect(model)
      end
    end

    test "leaves models that cache on their own, or not at all, unmarked" do
      for model <- [
            "openai:gpt-5.6-luna",
            "gpt-5.6-luna@openai",
            "google:gemini-3.5-flash",
            "google_vertex:gemini-2.5-flash",
            "openrouter:openai/gpt-5.6-luna",
            "azure:gpt-5.6-luna",
            "amazon_bedrock:meta.llama3-1-8b-instruct-v1:0",
            "amazon_bedrock:amazon.nova-lite-v1:0",
            "amazon_bedrock:us.amazon.nova-premier-v1:0",
            "nonexistent:claude-haiku-4-5",
            "claude-haiku-4-5",
            nil
          ] do
        refute marked?(conversation(), model), inspect(model)
      end
    end

    test "leaves caching to the user once the model tuple sets an option that places breakpoints" do
      bedrock_claude = "us.anthropic.claude-haiku-4-5-20251001-v1:0"

      for model <- [
            {:anthropic, "claude-haiku-4-5", provider_options: [anthropic_prompt_cache: false]},
            {:anthropic, "claude-haiku-4-5",
             provider_options: [anthropic: [anthropic_cache_messages: 2]]},
            {:anthropic, "claude-haiku-4-5",
             provider_options: %{"anthropic_prompt_cache_ttl" => "1h"}},
            {:amazon_bedrock, bedrock_claude, provider_options: [prompt_cache: false]},
            {:amazon_bedrock, bedrock_claude, provider_options: [cache_messages: 2]}
          ] do
        refute marked?(conversation(), model), inspect(model)
      end

      for model <- [
            {:anthropic, "claude-haiku-4-5", provider_options: [anthropic_top_k: 40]},
            {:openrouter, "anthropic/claude-haiku-4.5",
             provider_options: [openrouter_prompt_cache_key: "agent"]},
            {:azure, "claude-haiku-4-5", provider_options: [prompt_cache_key: "agent"]}
          ] do
        assert marked?(conversation(), model), inspect(model)
      end
    end

    test "leaves caching to the user once `config :req_llm` sets a cache option" do
      previous = Application.fetch_env(:req_llm, :anthropic)
      Application.put_env(:req_llm, :anthropic, provider_options: [anthropic_prompt_cache: true])

      on_exit(fn ->
        case previous do
          {:ok, config} -> Application.put_env(:req_llm, :anthropic, config)
          :error -> Application.delete_env(:req_llm, :anthropic)
        end
      end)

      refute marked?(conversation(), "anthropic:claude-haiku-4-5")
      assert marked?(conversation(), "azure:claude-haiku-4-5")
    end
  end
end
