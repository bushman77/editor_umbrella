defmodule Llm.Embeddings.LlamaCpp do
  @moduledoc "OpenAI-compatible client for a local llama.cpp embedding server."
  @behaviour Llm.Embeddings

  @default_host "127.0.0.1"
  @default_port 8091
  @default_model "jina-embeddings-v2-base-code"
  @default_dimensions 768
  @default_timeout 30_000
  @max_attempts 3

  @impl true
  @spec embed([String.t()], keyword()) :: {:ok, [Llm.Embeddings.vector()]} | {:error, term()}
  def embed(texts, opts \\ []) when is_list(texts) do
    with :ok <- validate_texts(texts),
         {:ok, response} <- request_embeddings(texts, opts),
         {:ok, vectors} <- decode_vectors(response, length(texts), dimensions(opts)) do
      {:ok, Enum.map(vectors, &normalize/1)}
    end
  end

  @impl true
  @spec health(keyword()) :: {:ok, map()} | {:error, term()}
  def health(opts \\ []) do
    with {:ok, health} <- get_json(url(opts, "/health"), opts),
         {:ok, props} <- get_json(url(opts, "/props"), opts),
         :ok <- verify_identity(props, opts),
         {:ok, [vector]} <- embed(["embedding health probe"], Keyword.put(opts, :attempts, 1)),
         :ok <- verify_vector(vector, dimensions(opts)) do
      {:ok,
       %{
         status: health_status(health),
         provider: :llama_cpp,
         model: model(opts),
         dimensions: length(vector),
         host: host(opts),
         port: port(opts),
         embedding: true
       }}
    end
  end

  defp request_embeddings(texts, opts) do
    body = %{model: model(opts), input: texts}
    attempts = Keyword.get(opts, :attempts, @max_attempts)
    do_request(body, opts, attempts)
  end

  defp do_request(_body, _opts, 0), do: {:error, :embedding_server_unavailable}

  defp do_request(body, opts, attempts) do
    result =
      request(opts, :post, url(opts, "/v1/embeddings"),
        json: body,
        receive_timeout: timeout(opts),
        connect_options: [timeout: timeout(opts)],
        retry: false
      )

    case result do
      {:ok, %Req.Response{status: status, body: response}} when status in 200..299 ->
        {:ok, response}

      {:ok, %Req.Response{status: 500, body: error_body}} ->
        if batch_size_error?(error_body) do
          {:error, {:batch_size_exceeded, error_body}}
        else
          retry(body, opts, attempts, {:http_status, 500})
        end

      {:ok, %Req.Response{status: status}} when status in [408, 429, 502, 503, 504] ->
        retry(body, opts, attempts, {:http_status, status})

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        retry(body, opts, attempts, {:request_failed, reason})
    end
  rescue
    exception -> retry(body, opts, attempts, {:request_failed, exception.__struct__})
  end

  defp batch_size_error?(body) do
    case body do
      %{"error" => %{"message" => message}} when is_binary(message) ->
        String.contains?(message, "too large to process")

      _ ->
        false
    end
  end

  defp retry(body, opts, attempts, reason) do
    if attempts > 1 do
      Process.sleep(min(100 * (4 - min(attempts, 3)), 300))
      do_request(body, opts, attempts - 1)
    else
      {:error, reason}
    end
  end

  defp get_json(target, opts) do
    case request(opts, :get, target, receive_timeout: timeout(opts), retry: false) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 and is_map(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:health_http_status, status}}

      {:error, reason} ->
        {:error, {:health_request_failed, reason}}
    end
  rescue
    exception -> {:error, {:health_request_failed, exception.__struct__}}
  end

  defp decode_vectors(%{"data" => rows}, expected, dimensions),
    do: decode_vectors(rows, expected, dimensions)

  defp decode_vectors(%{data: rows}, expected, dimensions),
    do: decode_vectors(rows, expected, dimensions)

  defp decode_vectors(rows, expected, dimensions)
       when is_list(rows) and length(rows) == expected do
    ordered = Enum.sort_by(rows, &field(&1, :index, 0))

    Enum.reduce_while(ordered, {:ok, []}, fn row, {:ok, acc} ->
      case field(row, :embedding) do
        vector when is_list(vector) ->
          case validate_vector(vector, dimensions) do
            :ok -> {:cont, {:ok, [Enum.map(vector, &to_float/1) | acc]}}
            error -> {:halt, error}
          end

        _ ->
          {:halt, {:error, :invalid_embedding_response}}
      end
    end)
    |> case do
      {:ok, vectors} -> {:ok, Enum.reverse(vectors)}
      error -> error
    end
  end

  defp decode_vectors(_response, _expected, _dimensions),
    do: {:error, :invalid_embedding_response}

  defp validate_vector(vector, dimensions) do
    cond do
      length(vector) != dimensions ->
        {:error, {:incompatible_dimensions, length(vector), dimensions}}

      Enum.any?(vector, &(not finite_number?(&1))) ->
        {:error, :nonfinite_embedding}

      Enum.all?(vector, &(to_float(&1) == 0.0)) ->
        {:error, :zero_embedding}

      true ->
        :ok
    end
  end

  defp verify_vector(vector, dimensions) do
    if length(vector) == dimensions and Enum.all?(vector, &finite_number?/1),
      do: :ok,
      else: {:error, :invalid_embedding_probe}
  end

  defp verify_identity(props, opts) do
    alias_name = field(props, :model_alias) || field(props, :model)
    modalities = field(props, :modalities, %{})
    capability = field(modalities, :embedding, field(props, :embedding))

    cond do
      not is_binary(alias_name) -> {:error, :unverified_embedding_server}
      capability == false -> {:error, :server_not_embedding_capable}
      alias_name != model(opts) -> {:error, {:wrong_embedding_model, alias_name, model(opts)}}
      true -> :ok
    end
  end

  defp health_status(body), do: field(body, :status, "ok")
  defp validate_texts([]), do: {:error, :empty_batch}

  defp validate_texts(texts) do
    if Enum.all?(texts, &(is_binary(&1) and String.valid?(&1))),
      do: :ok,
      else: {:error, :invalid_input}
  end

  defp normalize(vector) do
    norm = vector |> Enum.reduce(0.0, fn x, sum -> sum + x * x end) |> :math.sqrt()
    Enum.map(vector, &(&1 / norm))
  end

  defp finite_number?(value) when is_integer(value), do: true
  defp finite_number?(value) when is_float(value), do: value == value and abs(value) < 1.0e308
  defp finite_number?(_), do: false
  defp to_float(value) when is_integer(value), do: value / 1
  defp to_float(value) when is_float(value), do: value
  defp to_float(_), do: :nan

  defp field(map, key, default \\ nil)

  defp field(map, key, default) when is_map(map),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key), default))

  defp field(_, _, default), do: default

  defp request(opts, method, target, request_opts) do
    case Keyword.get(opts, :request) do
      fun when is_function(fun, 3) -> fun.(method, target, request_opts)
      _ -> apply(Req, method, [target, request_opts])
    end
  end

  defp host(opts), do: Keyword.get(opts, :host, setting(:host, @default_host))
  defp port(opts), do: Keyword.get(opts, :port, setting(:port, @default_port))
  defp model(opts), do: Keyword.get(opts, :model, setting(:model, @default_model))

  defp dimensions(opts),
    do: Keyword.get(opts, :dimensions, setting(:dimensions, @default_dimensions))

  defp timeout(opts), do: Keyword.get(opts, :timeout, setting(:timeout, @default_timeout))
  defp url(opts, path), do: "http://#{host(opts)}:#{port(opts)}#{path}"

  defp setting(key, default),
    do: Application.get_env(:llm, :embeddings, []) |> Keyword.get(key, default)
end
