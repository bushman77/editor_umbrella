defmodule Llm.Embeddings do
  @moduledoc "Provider boundary for local or explicitly configured code embeddings."

  @type vector :: [float()]

  @callback embed([String.t()], keyword()) :: {:ok, [vector()]} | {:error, term()}
  @callback health(keyword()) :: {:ok, map()} | {:error, term()}

  @doc "Embeds text with the configured provider. Disabled or failed services return an error."
  @spec embed([String.t()], keyword()) :: {:ok, [vector()]} | {:error, term()}
  def embed(texts, opts \\ []) when is_list(texts) do
    provider = Keyword.get(opts, :provider, config(:provider, :llama_cpp))

    if Keyword.get(opts, :enabled, config(:enabled, false)) do
      provider_module(provider).embed(texts, opts)
    else
      {:error, :disabled}
    end
  end

  @spec health(keyword()) :: {:ok, map()} | {:error, term()}
  def health(opts \\ []) do
    provider = Keyword.get(opts, :provider, config(:provider, :llama_cpp))

    if Keyword.get(opts, :enabled, config(:enabled, false)) do
      provider_module(provider).health(opts)
    else
      {:error, :disabled}
    end
  end

  defp provider_module(:llama_cpp), do: Llm.Embeddings.LlamaCpp
  defp provider_module("llama_cpp"), do: Llm.Embeddings.LlamaCpp
  defp provider_module(module) when is_atom(module), do: module
  defp provider_module(_), do: Llm.Embeddings.LlamaCpp

  defp config(key, default),
    do: Application.get_env(:llm, :embeddings, []) |> Keyword.get(key, default)
end
