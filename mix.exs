defmodule Legion.MixProject do
  use Mix.Project

  @version "0.7.0"
  @source_url "https://github.com/software-mansion/legion"

  def project do
    [
      app: :legion,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      elixirc_paths: elixirc_paths(Mix.env()),
      aliases: aliases(),
      # Hex
      package: package(),
      description: """
      Legion is an Elixir runtime for AI agents that live inside your application and get things done by writing code
      """,
      # Docs
      name: "Legion",
      docs: [
        main: "Legion",
        api_reference: false,
        source_ref: "v#{@version}",
        source_url: @source_url,
        extra_section: "GUIDES",
        formatters: ["html"],
        extras: [
          "LICENSE",
          "guides/installation.md": [title: "Installation"],
          "guides/integrating.md": [title: "Adding Legion to an existing app"],
          "guides/sandboxes.md": [title: "Sandboxes"],
          "guides/ash.md": [title: "Using Legion with Ash"],
          "guides/local_llms.md": [title: "Local LLMs"],
          "guides/mcp.md": [title: "Serving an agent over MCP"],
          "guides/observability.md": [title: "Observability"],
          "guides/legion_web.md": [title: "Monitoring agents with Legion Web"],
          "CHANGELOG.md": [title: "Changelog"]
        ],
        groups_for_modules: groups_for_modules()
      ]
    ]
  end

  def cli do
    [preferred_envs: [ci: :test]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  def application do
    [
      extra_applications: [:logger, :crypto]
    ]
  end

  defp groups_for_modules do
    [
      Core: [
        Legion,
        Legion.Agent,
        Legion.Tool
      ],
      Store: [~r/^Legion\.Store/],
      "Rate Limiting": [~r/^Legion\.RateLimiter/],
      Sandbox: [~r/^Legion\.Sandbox/, ~r/^Legion\.EvalGuard/],
      Runtime: [
        Legion.AgentServer,
        Legion.EvaluationSlots,
        Legion.Executor,
        Legion.Recovery,
        Legion.Telemetry
      ],
      MCP: [~r/^Legion\.MCP/],
      Observability: [~r/^Legion\.OpenTelemetry/],
      Tools: [~r/^Legion\.Tools\./]
    ]
  end

  defp deps do
    [
      {:ecto_sql, "~> 3.13"},
      {:req_llm, "~> 1.29"},
      {:vault, "~> 0.2"},
      {:jason, "~> 1.4"},
      {:telemetry, "~> 1.0"},
      {:nimble_options, "~> 1.0"},
      {:lua, "~> 1.0"},
      {:postgrex, "~> 0.22"},
      # Legion.MCP.Server; Legion.MCP.Plug needs plug too
      {:anubis_mcp, "~> 2.0", optional: true},
      {:plug, "~> 1.18", optional: true},
      {:opentelemetry_api, "~> 1.4", optional: true},
      # Legion.Sandbox.Kettlecorn; needs Elixir 1.20 and `mix kettlecorn.install`
      {:kettlecorn, "~> 0.5", optional: true},

      # Test and Dev
      {:ex_doc, ">= 0.0.0", only: :dev, runtime: false},
      {:makeup_syntect, "~> 0.1", only: :dev, runtime: false},
      {:credo, ">= 0.0.0", only: [:dev, :test], runtime: false},
      {:sobelow, ">= 0.0.0", only: [:dev, :test], runtime: false},
      {:mimic, "~> 1.7", only: :test},
      {:bandit, "~> 1.0", only: :test},
      {:opentelemetry, "~> 1.5", only: :test},
      {:opentelemetry_exporter, "~> 1.8", only: :test}
    ]
  end

  defp package do
    [
      maintainers: ["Software Mansion"],
      licenses: ["MIT"],
      links: %{
        Website: "https://swmansion.com/",
        Changelog: "#{@source_url}/blob/main/CHANGELOG.md",
        GitHub: @source_url
      },
      files: ~w(lib .formatter.exs mix.exs README* CHANGELOG* LICENSE*)
    ]
  end

  defp aliases do
    [
      release: [
        "cmd git tag v#{@version}",
        "cmd git push",
        "cmd git push --tags",
        "hex.publish --yes"
      ],
      ci: [
        "format --check-formatted",
        "deps.unlock --check-unused",
        "credo --strict",
        "sobelow --exit --skip",
        "test --exclude integration"
      ]
    ]
  end
end
