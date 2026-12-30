defmodule Llm.Settings do
  @moduledoc """
  User settings for the local LLM, saved as JSON and applied at runtime.

    * `profile` - model profile from `config/llama.exs` (`nil` = config default)
    * `temperature` - overrides the profile's sampling temperature (`nil` = profile)
    * `max_tool_rounds` - tool-call rounds per question in the editor

  The file lives at `:settings_path` (default
  `~/.config/editor_umbrella/llm_settings.json`). Missing or invalid values
  fall back to defaults, so a bad file never stops the app from booting.

  At boot `LLM_PROFILE`, when set, still wins over the saved profile, so a
  one-off `LLM_PROFILE=... mix phx.server` keeps working. Similarly,
  `LLM_MAX_TOOL_ROUNDS` can override a previously saved limit at startup.
  """

  require Logger

  @default_max_tool_rounds 12
  @max_tool_rounds_range 1..24
  @temperature_range {0.0, 2.0}

  @type t :: %{
          profile: String.t() | nil,
          temperature: float() | nil,
          max_tool_rounds: pos_integer(),
          venice_api_key: String.t() | nil
        }

  @type errors :: %{optional(atom()) => String.t()}

  @spec defaults() :: t()
  def defaults,
    do: %{
      profile: nil,
      temperature: nil,
      max_tool_rounds: @default_max_tool_rounds,
      venice_api_key: nil
    }

  @spec max_tool_rounds_range() :: Range.t()
  def max_tool_rounds_range, do: @max_tool_rounds_range

  @doc "The tool-round limit currently in effect."
  @spec max_tool_rounds() :: pos_integer()
  def max_tool_rounds, do: Application.get_env(:llm, :max_tool_rounds, @default_max_tool_rounds)

  @doc "Settings as they are now in effect, for showing in a form."
  @spec current() :: t()
  def current do
    %{
      profile: Llm.Profiles.current(),
      temperature: Application.get_env(:llm, :temperature),
      max_tool_rounds: max_tool_rounds(),
      venice_api_key: Application.get_env(:llm, :venice_api_key)
    }
  end

  @doc """
  Validates form params (string or atom keys, string or number values).
  Blank `profile`/`temperature` mean "use the default".
  """
  @spec cast(map()) :: {:ok, t()} | {:error, errors()}
  def cast(params) when is_map(params) do
    {settings, errors} =
      {defaults(), %{}}
      |> cast_field(:profile, param(params, :profile), &cast_profile/1)
      |> cast_field(:temperature, param(params, :temperature), &cast_temperature/1)
      |> cast_field(:max_tool_rounds, param(params, :max_tool_rounds), &cast_rounds/1)
      |> cast_field(:venice_api_key, param(params, :venice_api_key), &cast_venice_api_key/1)

    if errors == %{}, do: {:ok, settings}, else: {:error, errors}
  end

  @doc "Reads saved settings; returns defaults when the file is missing or invalid."
  @spec load() :: t()
  def load do
    with {:ok, body} <- File.read(path()),
         {:ok, params} when is_map(params) <- Jason.decode(body),
         {:ok, settings} <- cast(params) do
      settings
    else
      {:error, :enoent} ->
        defaults()

      other ->
        Logger.warning("Ignoring invalid LLM settings in #{path()}: #{inspect(other)}")
        defaults()
    end
  end

  @spec save(t()) :: :ok | {:error, term()}
  def save(settings) when is_map(settings) do
    file = path()

    with :ok <- File.mkdir_p(Path.dirname(file)) do
      File.write(file, Jason.encode_to_iodata!(settings, pretty: true))
    end
  end

  @doc """
  Applies settings to the runtime config. `LLM_PROFILE` overrides the saved
  profile only when `boot?: true`.
  """
  @spec apply(t(), keyword()) :: :ok
  def apply(settings, opts \\ []) when is_map(settings) do
    boot? = Keyword.get(opts, :boot?, false)

    profile =
      if boot?,
        do: blank_to_nil(System.get_env("LLM_PROFILE")) || settings.profile,
        else: settings.profile

    if profile, do: Llm.Profiles.activate(profile)

    case settings.temperature do
      nil -> Application.delete_env(:llm, :temperature)
      temperature -> Application.put_env(:llm, :temperature, temperature)
    end

    case settings.venice_api_key do
      nil -> Application.delete_env(:llm, :venice_api_key)
      key -> Application.put_env(:llm, :venice_api_key, key)
    end

    settings =
      if boot? and Llm.backend() == :venice do
        %{settings | max_tool_rounds: 24}
      else
        settings
      end

    rounds = if boot?, do: boot_rounds(settings.max_tool_rounds), else: settings.max_tool_rounds
    Application.put_env(:llm, :max_tool_rounds, rounds)
  end

  defp boot_rounds(saved) do
    case blank_to_nil(System.get_env("LLM_MAX_TOOL_ROUNDS")) do
      nil ->
        saved

      value ->
        case cast_rounds(value) do
          {:ok, rounds} ->
            rounds

          {:error, reason} ->
            Logger.warning("Ignoring LLM_MAX_TOOL_ROUNDS: #{reason}")
            saved
        end
    end
  end

  @doc """
  Validates, saves and applies new settings. Restarts llama-server when the
  profile changed, because the model is chosen at process start.
  """
  @spec update(map()) ::
          {:ok, t(), %{restart_required?: boolean()}} | {:error, errors() | term()}
  def update(params) when is_map(params) do
    previous_profile = Llm.Profiles.current()

    with {:ok, settings} <- cast(params),
         :ok <- save(settings) do
      :ok = __MODULE__.apply(settings)
      {:ok, settings, %{restart_required?: settings.profile not in [nil, previous_profile]}}
    end
  end

  @spec path() :: String.t()
  def path do
    Application.get_env(:llm, :settings_path) ||
      Path.join(:filename.basedir(:user_config, "editor_umbrella"), "llm_settings.json")
  end

  # -- casting ---------------------------------------------------------------

  defp cast_field({settings, errors}, key, raw, caster) do
    case caster.(raw) do
      {:ok, value} -> {Map.put(settings, key, value), errors}
      {:error, message} -> {settings, Map.put(errors, key, message)}
    end
  end

  defp cast_venice_api_key(raw) do
    case blank_to_nil(raw) do
      nil -> {:ok, nil}
      key -> {:ok, String.trim(key)}
    end
  end

  defp cast_profile(raw) do
    case blank_to_nil(raw) do
      nil ->
        {:ok, nil}

      name ->
        if name in Llm.Profiles.names(),
          do: {:ok, name},
          else: {:error, "unknown profile #{inspect(name)}"}
    end
  end

  defp cast_temperature(raw) do
    {min, max} = @temperature_range

    case to_number(blank_to_nil(raw)) do
      nil -> {:ok, nil}
      value when is_number(value) and value >= min and value <= max -> {:ok, value / 1}
      _invalid -> {:error, "must be a number from #{min} to #{max}"}
    end
  end

  defp cast_rounds(raw) do
    case to_number(blank_to_nil(raw)) do
      nil ->
        {:ok, @default_max_tool_rounds}

      value when is_integer(value) ->
        if value in @max_tool_rounds_range,
          do: {:ok, value},
          else: rounds_error()

      _invalid ->
        rounds_error()
    end
  end

  defp rounds_error do
    {:error,
     "must be a whole number from #{@max_tool_rounds_range.first} to #{@max_tool_rounds_range.last}"}
  end

  defp param(params, key), do: Map.get(params, key, Map.get(params, Atom.to_string(key)))

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: String.trim(value))

  defp blank_to_nil(value), do: value

  defp to_number(nil), do: nil
  defp to_number(value) when is_number(value), do: value

  defp to_number(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} ->
        integer

      _not_integer ->
        case Float.parse(value) do
          {float, ""} -> float
          _invalid -> :invalid
        end
    end
  end

  defp to_number(_value), do: :invalid
end
