defmodule Llm.Memory.Journal do
  @moduledoc """
  DETS-backed assignment journal. Pattern follows Llm.ConversationStore:
  survives BEAM restarts, no database required, available headless.

  Every operation degrades to an error result or an empty list rather than
  raising: memory must never block an agent run.

  Rows are keyed `{workspace_root, id}` so a recall matches only the project
  it asks about. Keyed by `id` alone, `recall/3` had to read every episode of
  every project into Elixir, build a struct for each and filter afterwards --
  with several repositories sharing one journal, every question paid for every
  project's history. Rows written under the old key are migrated on boot.
  """

  use GenServer

  require Logger

  alias Llm.Memory.{Episode, Scoring}

  @table :llm_assignment_episodes
  @path Path.expand("~/.config/editor_umbrella/assignment_episodes.dets")

  # Overridable so a test can use its own file and table instead of the
  # developer's real journal, which is why this module had no tests.

  # DETS fsyncs on demand, so syncing every insert costs one per agent run for
  # no benefit: a lost tail of episodes is a lost suggestion, not lost work.
  @sync_every 20

  # Recall cost grows with the file, and decay means an old episode is ranked
  # near zero long before this: past it, it is only slowing recall down.
  @prune_older_than_days 180

  # -- Client -----------------------------------------------------------------
  @spec record(Episode.t()) :: :ok | {:error, term()}
  def record(%Episode{} = episode), do: GenServer.call(__MODULE__, {:record, episode})
  @spec recall(String.t(), String.t(), keyword()) :: [Episode.t()]
  def recall(root, question, opts \\ []),
    do: GenServer.call(__MODULE__, {:recall, root, question, opts})

  @spec clear() :: :ok
  def clear, do: GenServer.call(__MODULE__, :clear)

  @doc "Flushes pending writes to disk. Called on shutdown; exposed for tests."
  @spec sync() :: :ok
  def sync, do: GenServer.call(__MODULE__, :sync)

  # -- Server -----------------------------------------------------------------
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    path = Keyword.get(opts, :path, @path)
    File.mkdir_p(Path.dirname(path))

    case :dets.open_file(Keyword.get(opts, :table, @table),
           file: String.to_charlist(path),
           repair: true
         ) do
      {:ok, table} ->
        {:ok, %{table: table, unsynced: 0}, {:continue, :tidy}}

      {:error, reason} ->
        # Degraded mode: the app runs, memory is simply unavailable.
        {:ok, %{table: nil, error: reason}}
    end
  end

  @impl true
  def handle_continue(:tidy, %{table: table} = state) do
    migrated = migrate_legacy_keys(table)
    pruned = prune_expired(table)

    if migrated > 0 or pruned > 0 do
      :dets.sync(table)
      Logger.info("Memory journal: migrated #{migrated} row(s), pruned #{pruned} expired")
    end

    {:noreply, state}
  end

  @impl true
  def handle_call(:clear, _from, %{table: nil} = state), do: {:reply, :ok, state}

  def handle_call(:clear, _from, %{table: table} = state) do
    :dets.delete_all_objects(table)
    :dets.sync(table)
    {:reply, :ok, %{state | unsynced: 0}}
  end

  def handle_call(:sync, _from, %{table: nil} = state), do: {:reply, :ok, state}

  def handle_call(:sync, _from, %{table: table} = state) do
    :dets.sync(table)
    {:reply, :ok, %{state | unsynced: 0}}
  end

  def handle_call(_call, _from, %{table: nil} = state), do: {:reply, degraded(state), state}

  def handle_call({:record, episode}, _from, %{table: table} = state) do
    :dets.insert(table, {key(episode), episode})

    {:reply, :ok, maybe_sync(state, table)}
  end

  def handle_call({:recall, root, question, opts}, _from, %{table: table} = state) do
    episodes =
      table
      # Only this project's rows cross out of DETS.
      |> :dets.match_object({{root, :_}, :_})
      |> Enum.map(fn {_key, episode} -> episode end)
      |> Scoring.rank(question)
      |> Enum.take(Keyword.get(opts, :limit, 5))

    {:reply, episodes, state}
  end

  @impl true
  def terminate(_reason, %{table: table}) when table != nil do
    :dets.sync(table)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # -- Private ----------------------------------------------------------------

  defp key(%Episode{workspace_root: root, id: id}), do: {root, id}

  defp maybe_sync(%{unsynced: unsynced} = state, table) do
    if unsynced + 1 >= @sync_every do
      :dets.sync(table)
      %{state | unsynced: 0}
    else
      %{state | unsynced: unsynced + 1}
    end
  end

  # Rows written before the key carried the root are keyed by the id binary.
  # Rewriting them keeps existing memory rather than stranding it behind a
  # pattern that can no longer match it.
  defp migrate_legacy_keys(table) do
    table
    |> :dets.match_object({:_, :_})
    |> Enum.filter(fn {k, _episode} -> is_binary(k) end)
    |> Enum.reduce(0, fn {old_key, episode}, count ->
      case episode do
        %Episode{} = episode ->
          :dets.insert(table, {key(episode), episode})
          :dets.delete(table, old_key)
          count + 1

        _not_an_episode ->
          :dets.delete(table, old_key)
          count
      end
    end)
  end

  defp prune_expired(table) do
    cutoff = DateTime.add(DateTime.utc_now(), -@prune_older_than_days * 86_400, :second)

    table
    |> :dets.match_object({{:_, :_}, :_})
    |> Enum.reduce(0, fn {dets_key, episode}, count ->
      if expired?(episode, cutoff) do
        :dets.delete(table, dets_key)
        count + 1
      else
        count
      end
    end)
  end

  defp expired?(%Episode{recorded_at: %DateTime{} = recorded_at}, cutoff),
    do: DateTime.compare(recorded_at, cutoff) == :lt

  defp expired?(_episode, _cutoff), do: false

  defp degraded(%{error: reason}), do: {:error, {:store_unavailable, reason}}
  defp degraded(_), do: {:error, :store_unavailable}
end
