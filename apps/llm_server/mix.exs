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
      {:jason, "~> 1.4"},
      {:plug, "~> 1.18"}
    ] ++ axon_backend_deps()
  end

  # Bumblebee pulls in Nx, EXLA and a ~200 MB XLA archive, and EXLA compiles
  # against it on first build. Nothing else in the umbrella needs any of that,
  # so -- exactly like `:llm`'s `llama_cpp_ex` -- the stack is opt-in:
  #
  #     LLM_BACKEND=axon mix deps.get
  #
  # `optional: true` would not do this: Mix still refuses to compile an app
  # whose own declared dependency is unfetched, which would block boot for
  # everyone on llama.cpp.
  defp axon_backend_deps do
    if System.get_env("LLM_BACKEND") == "axon" do
      [
        {:bumblebee, "~> 0.6"},
        {:exla, "~> 0.9"},
        {:nx, "~> 0.9"},
        {:tokenizers, "~> 0.5"}
      ]
    else
      []
    end
  end
end
