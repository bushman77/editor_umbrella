defmodule LlmServer.MixProject do
  use Mix.Project

  def project do
    [
      app: :llm_server,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {LlmServer.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:bandit, "~> 1.12"},
      # Bumblebee 0.7 is the first release with a Qwen3 module; 0.8 moved the
      # stack to Nx 1.0. Nx was not in mix.lock before this app, so nothing
      # here had to be matched to an existing entry.
      {:bumblebee, "~> 0.8"},
      {:exla, "~> 1.0"},
      {:jason, "~> 1.4"},
      {:nx, "~> 1.0"},
      {:plug, "~> 1.18"},
      {:tokenizers, "~> 0.4"}
    ]
  end
end
