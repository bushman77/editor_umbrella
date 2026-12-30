defmodule Llm.Profiles do
  @moduledoc """
  Model profiles from `config/llama.exs`, switchable at runtime.

  The config exposes every profile under `:profiles` and the one chosen at
  boot under `:profile`. Activating a profile rewrites the runtime `:llm`
  keys that `Llm.LlamaServer`, `Llm.Client` and `Llm.Budget` read; it does
  not restart llama-server (see `Llm.Settings.update/1`).
  """

  @type profile :: %{
          required(:name) => String.t(),
          required(:path) => String.t(),
          optional(atom()) => term()
        }

  @doc "Profile names, sorted."
  @spec names() :: [String.t()]
  def names, do: all() |> Map.keys() |> Enum.sort()

  @doc "The active profile name."
  @spec current() :: String.t() | nil
  def current, do: Application.get_env(:llm, :profile)

  @spec fetch(String.t()) :: {:ok, profile()} | :error
  def fetch(name) when is_binary(name), do: Map.fetch(all(), name)
  def fetch(_name), do: :error

  @doc """
  The `:llm` application env entries a profile controls. Pure: the result
  can be inspected or applied with `Application.put_all_env/1`.
  """
  @spec env_for(String.t(), profile()) :: keyword()
  def env_for(name, profile) when is_binary(name) and is_map(profile) do
    backend = Map.get(profile, :backend, :http)

    if backend == :venice do
      [
        profile: name,
        backend: :venice,
        venice_model: profile.name,
        venice_context: Map.get(profile, :context_size, 131_072),
        venice_output: Map.get(profile, :max_tokens, 8_192),
        sampling: Map.get(profile, :sampling, []),
        extra_args: Map.get(profile, :extra_args, [])
      ]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    else
      [
        profile: name,
        backend: backend,
        model_name: profile.name,
        alias: profile.name,
        model: profile.path,
        llama_dir: Map.get(profile, :llama_dir),
        llama_server_path: Map.get(profile, :llama_server_path),
        bundled_libs: Map.get(profile, :bundled_libs, false),
        gpu_layers: Map.get(profile, :gpu_layers),
        context_size: Map.get(profile, :context_size),
        max_tokens: Map.get(profile, :max_tokens),
        micro_batch_size: Map.get(profile, :micro_batch_size),
        sampling: Map.get(profile, :sampling, []),
        extra_args: Map.get(profile, :extra_args, [])
      ]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    end
  end

  @doc "Makes `name` the active profile in the runtime config."
  @spec activate(String.t()) :: :ok | {:error, :unknown_profile}
  def activate(name) do
    case fetch(name) do
      {:ok, profile} ->
        Application.put_all_env(llm: env_for(name, profile))

      :error ->
        {:error, :unknown_profile}
    end
  end

  defp all, do: Application.get_env(:llm, :profiles, %{})
end
