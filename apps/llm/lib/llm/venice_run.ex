defmodule Llm.VeniceRun do
  @moduledoc """
  Usage for a synchronous tool loop. Each LiveView task or CLI invocation owns
  its counters. Never retain messages, file contents or credentials. The USD
  stop applies between requests, including the forced final synthesis.
  """
  require Logger

  @spec watch(pid(), reference(), (-> term())) :: term()
  def watch(owner, ref, fun) do
    key = {__MODULE__, :observer}
    previous = Process.put(key, {owner, ref})

    try do
      fun.()
    after
      if previous, do: Process.put(key, previous), else: Process.delete(key)
    end
  end

  @spec progress(map()) :: :ok
  def progress(fields) do
    if observer = Process.get({__MODULE__, :observer}) do
      {owner, ref} = observer
      send(owner, {:llm_progress, ref, fields})
    end

    :ok
  end

  @spec track((-> term())) :: term()
  def track(fun) do
    if Llm.backend() == :venice and is_nil(Process.get(__MODULE__)) do
      start = System.monotonic_time(:millisecond)

      Process.put(__MODULE__, %{
        model: Application.get_env(:llm, :venice_model),
        limit: Application.get_env(:llm, :venice_limit_cents, 25) * 10_000_000,
        calls: 0,
        input: 0,
        output: 0,
        usd: 0,
        diem: 0,
        missing: 0,
        tools: 0,
        duplicates: 0,
        reads: MapSet.new(),
        compactions: 0,
        stop: :exception,
        blocked: nil
      })

      try do
        result = fun.()

        update(fn s ->
          reason =
            cond do
              match?({:error, _}, result) -> s.blocked || :error
              s.stop == :exception -> :completed
              true -> s.stop
            end

          %{s | stop: reason}
        end)

        result
      after
        s = Process.delete(__MODULE__)
        elapsed = System.monotonic_time(:millisecond) - start

        Logger.info(
          "Venice assignment model=#{s.model} elapsed_ms=#{elapsed} " <>
            "requests=#{s.calls} tools=#{s.tools} repeated_reads=#{s.duplicates} " <>
            "compactions=#{s.compactions} input=#{s.input} output=#{s.output} " <>
            "reported_usd=#{dollars(s.usd)} diem=#{s.diem} incomplete_usage=#{s.missing} " <>
            "termination=#{s.stop}"
        )
      end
    else
      fun.()
    end
  end

  @doc "Soft review targets, leaving room for one final answer. Provider usage can overshoot."
  @spec review_target?() :: boolean()
  def review_target? do
    case Process.get(__MODULE__) do
      %{input: input, usd: usd, calls: n} when n > 0 ->
        input + div(input, n) >= 90_000 or usd + div(usd, n) >= 5_000_000

      _ ->
        false
    end
  end

  @doc "Reserve the final 20% or two average requests for synthesis, whichever is larger."
  @spec reserve_final?() :: boolean()
  def reserve_final? do
    case Process.get(__MODULE__) do
      %{calls: n, limit: limit, usd: used} when n > 0 ->
        limit - used <= max(div(limit, 5), div(2 * used, n))

      _ ->
        false
    end
  end

  @spec allow() :: :ok | {:error, atom()}
  def allow do
    case Process.get(__MODULE__) do
      %{blocked: reason} when not is_nil(reason) -> {:error, reason}
      _ -> :ok
    end
  end

  @spec record(map()) :: :ok
  def record(body) do
    update(fn s ->
      usage = body["usage"] || %{}
      cost = body["cost"] || %{}
      input = usage["prompt_tokens"]
      output = usage["completion_tokens"]
      usd = cost["usd"]
      diem = cost["diem"]
      priced = is_number(usd) and usd >= 0
      amount = if priced, do: round(usd * 1_000_000_000), else: 0
      total = s.usd + amount

      blocked =
        cond do
          not priced -> :venice_cost_unknown
          total >= s.limit -> :venice_spend_limit
          true -> nil
        end

      complete = priced and is_integer(input) and is_integer(output)

      Logger.info(
        "Venice request=#{s.calls + 1} model=#{s.model} " <>
          "input=#{inspect(input)} output=#{inspect(output)} usd=#{inspect(usd)} " <>
          "cumulative_usd=#{dollars(total)}"
      )

      if blocked, do: Logger.warning("Further Venice requests blocked: #{blocked}")

      %{
        s
        | calls: s.calls + 1,
          usd: total,
          blocked: blocked,
          input: s.input + tokens(input),
          output: s.output + tokens(output),
          diem: s.diem + if(is_number(diem), do: diem, else: 0),
          missing: s.missing + if(complete, do: 0, else: 1)
      }
    end)
  end

  @spec tool(String.t(), term()) :: :ok
  def tool(name, args) do
    update(fn s ->
      s = %{s | tools: s.tools + 1}

      if name == "editor_read_file" do
        key = :crypto.hash(:sha256, :erlang.term_to_binary(args, [:deterministic]))
        duplicate = MapSet.member?(s.reads, key)
        if duplicate, do: Logger.debug("Repeated file read with identical arguments")

        %{
          s
          | reads: MapSet.put(s.reads, key),
            duplicates: s.duplicates + if(duplicate, do: 1, else: 0)
        }
      else
        s
      end
    end)
  end

  @spec compacted() :: :ok
  def compacted, do: update(fn s -> %{s | compactions: s.compactions + 1} end)

  @spec finalizing(term()) :: :ok
  def finalizing(reason) do
    stop = if is_integer(reason), do: :round_limit, else: reason
    update(fn s -> %{s | stop: stop} end)
  end

  defp update(fun) do
    if state = Process.get(__MODULE__) do
      next = fun.(state)
      Process.put(__MODULE__, next)

      next
      |> Map.take([:calls, :input, :output, :tools, :duplicates, :missing, :diem])
      |> Map.put(:usd, dollars(next.usd))
      |> progress()
    end

    :ok
  end

  defp tokens(n) when is_integer(n) and n >= 0, do: n
  defp tokens(_), do: 0
  defp dollars(n), do: :erlang.float_to_binary(n / 1_000_000_000, decimals: 9)
end
