defmodule Llm.Venice do
  @moduledoc "Opt-in hosted inference. Only send credentials to the fixed Venice endpoint."

  @url "https://api.venice.ai/api/v1/chat/completions"

  @spec setting(atom(), term()) :: term()
  def setting(key, local) do
    case {Llm.backend(), key} do
      {:venice, :context_size} -> Application.get_env(:llm, :venice_context, 131_072)
      {:venice, :max_tokens} -> Application.get_env(:llm, :venice_output, 8_192)
      _ -> local
    end
  end

  @spec ready() :: :ok | {:error, atom()}
  def ready do
    with {:ok, _, _} <- credentials(), do: :ok
  end

  defp credentials do
    key = String.trim(System.get_env("VENICE_API_KEY") || "")
    model = String.trim(Application.get_env(:llm, :venice_model) || "")

    cond do
      key == "" -> {:error, :missing_venice_api_key}
      model == "" -> {:error, :missing_venice_model}
      true -> {:ok, key, model}
    end
  end

  @spec request(map()) :: {:ok, map()} | {:error, term()}
  def request(payload) do
    with :ok <- Llm.VeniceRun.allow(),
         {:ok, key, model} <- credentials() do
      post = Application.get_env(:llm, :venice_post, &Req.post/2)

      opts = [
        auth: {:bearer, key},
        json: Map.put(payload, :model, model),
        redirect: false,
        retry: false,
        receive_timeout: 120_000
      ]

      case post.(@url, opts) do
        {:ok, %{status: 200, body: %{"choices" => [_ | _]} = body}} ->
          Llm.VeniceRun.record(body)
          {:ok, body}

        {:ok, %{status: 200}} ->
          {:error, :invalid_venice_response}

        {:ok, %{status: status}} ->
          {:error, {:venice_http_error, status}}

        {:error, _} ->
          {:error, :venice_transport_error}
      end
    end
  rescue
    _ -> {:error, :venice_transport_error}
  end
end
