defmodule Llm.Venice do
  @moduledoc "Opt-in hosted inference. Only send credentials to the fixed Venice endpoint."
  require Logger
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
    key =
      String.trim(
        Application.get_env(:llm, :venice_api_key) ||
          System.get_env("VENICE_API_KEY") || ""
      )

    model =
      String.trim(
        Application.get_env(:llm, :venice_model) ||
          System.get_env("VENICE_MODEL") || ""
      )

    cond do
      key == "" -> {:error, :missing_venice_api_key}
      model == "" -> {:error, :missing_venice_model}
      true -> {:ok, key, model}
    end
  end

  @max_retries 3
  @base_retry_ms 1_000

  @spec request(map()) :: {:ok, map()} | {:error, term()}
  def request(payload) do
    request_with_retry(payload, 0)
  end

  defp request_with_retry(payload, attempt) when attempt >= @max_retries do
    {:error, :venice_rate_limited}
  end

  defp request_with_retry(payload, attempt) do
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

        {:ok, %{status: 429} = response} ->
          wait_ms = retry_after_ms(response, attempt)

          Logger.warning(
            "Venice rate limited (attempt #{attempt + 1}/#{@max_retries}), " <>
              "retrying in #{wait_ms}ms"
          )

          Process.sleep(wait_ms)
          request_with_retry(payload, attempt + 1)

        {:ok, %{status: status}} ->
          {:error, {:venice_http_error, status}}

        {:error, _} ->
          {:error, :venice_transport_error}
      end
    end
  rescue
    _ -> {:error, :venice_transport_error}
  end

  defp retry_after_ms(response, attempt) do
    case Req.Response.get_header(response, "retry-after") do
      [seconds] ->
        case Integer.parse(seconds) do
          {n, ""} -> n * 1_000
          _ -> (@base_retry_ms * :math.pow(2, attempt)) |> round()
        end

      _ ->
        (@base_retry_ms * :math.pow(2, attempt)) |> round()
    end
  end
end
