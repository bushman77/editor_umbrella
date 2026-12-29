defmodule Llm.MixProject do
  use Mix.Project

  def project do
    [
      app: :llm,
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
      extra_applications: [:logger, :crypto],
      mod: {Llm.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:symbrella_core, path: "../../packages/symbrella_core"},
      {:jason, "~> 1.4"},
      {:req, "~> 0.5"}
    ] ++ cpp_backend_deps()
  end

  # The in-process backend (Llm.CppClient) builds C++ NIFs, so it is opt-in:
  #
  #     LLM_CPP_BACKEND=1 mix deps.get
  #
  # `optional: true` does NOT do this -- it only tells libraries that depend on
  # this app that they need not supply the package. For the app declaring it,
  # Mix still refuses to compile until the dependency is fetched, which blocks
  # boot for everyone on the HTTP backend.
  defp cpp_backend_deps do
    if System.get_env("LLM_CPP_BACKEND") in ~w(1 true),
      do: [{:llama_cpp_ex, "~> 0.8.40"}],
      else: []
  end
end
