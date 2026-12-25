defmodule Llm.Memory.Journal do
  @moduledoc """
  DETS-backed assignment journal. Pattern follows Llm.ConversationStore:
  survives BEAM restarts, no database required, available headless.

  Every operation degrades to an error result or an empty list rather than
  raising: memory must never block an agent run.
  """

  use GenServer

  alias Llm.Memory.{Episode, Scoring}

  @table :llm_assignment_episodes
  @path Path.expand("~/.config/editor_umbrella/assignment_episodes.dets")

  # -- Client -----------------------------------------------------------------
  @spec record(Episode.t()) :: :ok | {:error, term()}
  def record(%Episode{} = episode), do: GenServer.call(__MODULE__, {:record, episode})
  @spec recall(String.t(), String.t(), keyword()) :: [Episode.t()]
  def recall(root, question, opts \\ []),
    do: GenServer.call(__MODULE__, {:recall, root, question, opts})

  @spec clear() :: :ok
  def clear, do: GenServer.call(__MODULE__, :clear)

  # -- Server -----------------------------------------------------------------
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    File.mkdir_p(Path.dirname(@path))

    case :dets.open_file(@table, file: String.to_charlist(@path), repair: true) do
      {:ok, table} ->
        {:ok, %{table: table}}

      {:error, reason} ->
        # Degraded mode: the app runs, memory is simply unavailable.
        {:ok, %{table: nil, error: reason}}
    end
  end

  @impl true
  def handle_call(:clear, _from, %{table: nil} = state), do: {:reply, :ok, state}

  def handle_call(:clear, _from, %{table: table} = state) do
    :dets.delete_all_objects(table)
    :dets.sync(table)
    {:reply, :ok, state}
  end

  def handle_call(_call, _from, %{table: nil} = state), do: {:reply, degraded(state), state}

  def handle_call({:record, episode}, _from, %{table: table} = state) do
    :dets.insert(table, {episode.id, episode})
    :dets.sync(table)
    {:reply, :ok, state}
  end

  def handle_call({:recall, root, question, opts}, _from, %{table: table} = state) do
    episodes =
      table
      |> :dets.match_object({:_, :_})
      |> Enum.map(fn {_id, episode} -> episode end)
      |> Enum.filter(&(&1.workspace_root == root))
      |> Scoring.rank(question)
      |> Enum.take(Keyword.get(opts, :limit, 5))

    {:reply, episodes, state}
  end

  defp degraded(%{error: reason}), do: {:error, {:store_unavailable, reason}}
  defp degraded(_), do: {:error, :store_unavailable}
end
