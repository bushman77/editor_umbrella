defmodule Llm.SettingsTest do
  # Not async: reads and writes :llm application env.
  use ExUnit.Case, async: false

  alias Llm.Profiles
  alias Llm.Settings

  @env_keys [
    :profiles,
    :profile,
    :model_name,
    :alias,
    :model,
    :llama_dir,
    :llama_server_path,
    :bundled_libs,
    :gpu_layers,
    :context_size,
    :max_tokens,
    :micro_batch_size,
    :sampling,
    :extra_args,
    :temperature,
    :max_tool_rounds,
    :settings_path
  ]

  @profiles %{
    "small" => %{
      name: "Org/Small",
      path: "~/models/small.gguf",
      context_size: 49_152,
      max_tokens: 16_384,
      micro_batch_size: 512,
      sampling: [temperature: 0.7, top_p: 0.8],
      extra_args: []
    },
    "big" => %{
      name: "Org/Big-A3B",
      path: "~/models/big.gguf",
      context_size: 32_768,
      max_tokens: 4_096,
      micro_batch_size: 256,
      sampling: [temperature: 0.6],
      extra_args: ["--n-cpu-moe", "30"]
    }
  }

  setup do
    saved = Map.new(@env_keys, &{&1, Application.fetch_env(:llm, &1)})
    saved_env_profile = System.get_env("LLM_PROFILE")
    saved_rounds = System.get_env("LLM_MAX_TOOL_ROUNDS")
    System.delete_env("LLM_MAX_TOOL_ROUNDS")

    path =
      Path.join(System.tmp_dir!(), "llm_settings_#{System.unique_integer([:positive])}.json")

    Application.put_env(:llm, :settings_path, path)
    Application.put_env(:llm, :profiles, @profiles)
    Application.put_env(:llm, :profile, "small")
    System.delete_env("LLM_PROFILE")

    on_exit(fn ->
      File.rm(path)

      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:llm, key, value)
        {key, :error} -> Application.delete_env(:llm, key)
      end)

      if saved_rounds,
        do: System.put_env("LLM_MAX_TOOL_ROUNDS", saved_rounds),
        else: System.delete_env("LLM_MAX_TOOL_ROUNDS")

      if saved_env_profile,
        do: System.put_env("LLM_PROFILE", saved_env_profile),
        else: System.delete_env("LLM_PROFILE")
    end)

    %{path: path}
  end

  describe "Profiles" do
    test "lists names and activates a profile's runtime config" do
      assert Profiles.names() == ["big", "small"]

      assert Profiles.activate("big") == :ok
      assert Profiles.current() == "big"
      assert Application.get_env(:llm, :model) == "~/models/big.gguf"
      assert Application.get_env(:llm, :alias) == "Org/Big-A3B"
      assert Application.get_env(:llm, :model_name) == "Org/Big-A3B"
      assert Application.get_env(:llm, :context_size) == 32_768
      assert Application.get_env(:llm, :extra_args) == ["--n-cpu-moe", "30"]

      assert Profiles.activate("nope") == {:error, :unknown_profile}
      assert Profiles.current() == "big"
    end
  end

  describe "cast/1" do
    test "accepts form strings and blank defaults" do
      assert Settings.cast(%{
               "profile" => "big",
               "temperature" => "0.4",
               "max_tool_rounds" => "8"
             }) ==
               {:ok, %{profile: "big", temperature: 0.4, max_tool_rounds: 8}}

      assert Settings.cast(%{"profile" => "", "temperature" => " ", "max_tool_rounds" => ""}) ==
               {:ok, %{profile: nil, temperature: nil, max_tool_rounds: 12}}

      assert {:ok, %{max_tool_rounds: 24}} = Settings.cast(%{max_tool_rounds: 24})
      assert {:error, _} = Settings.cast(%{max_tool_rounds: 25})
      assert {:ok, %{temperature: 1.0}} = Settings.cast(%{temperature: 1})
    end

    test "reports every invalid field" do
      assert {:error, errors} =
               Settings.cast(%{
                 "profile" => "huge",
                 "temperature" => "3",
                 "max_tool_rounds" => "2.5"
               })

      assert errors.profile =~ "unknown profile"
      assert errors.temperature =~ "0.0 to 2.0"
      assert errors.max_tool_rounds =~ "1 to 24"

      assert {:error, %{temperature: _}} = Settings.cast(%{"temperature" => "warm"})
      assert {:error, %{max_tool_rounds: _}} = Settings.cast(%{"max_tool_rounds" => "0"})
    end
  end

  describe "load/save/apply" do
    test "round-trips through the settings file", %{path: path} do
      settings = %{profile: "big", temperature: 0.3, max_tool_rounds: 9}

      assert Settings.save(settings) == :ok
      assert File.exists?(path)
      assert Settings.load() == settings
    end

    test "missing or corrupt files fall back to defaults", %{path: path} do
      assert Settings.load() == Settings.defaults()

      File.write!(path, "{not json")
      assert Settings.load() == Settings.defaults()

      File.write!(path, ~s({"profile": "deleted-profile"}))
      assert Settings.load() == Settings.defaults()
    end

    test "apply sets profile, temperature override and tool rounds" do
      Settings.apply(%{profile: "big", temperature: 0.2, max_tool_rounds: 3})

      assert Profiles.current() == "big"
      assert Llm.Sampling.value(:temperature) == 0.2
      assert Settings.max_tool_rounds() == 3

      Settings.apply(%{profile: nil, temperature: nil, max_tool_rounds: 6})

      assert Profiles.current() == "big"
      assert Llm.Sampling.value(:temperature) == 0.6
      assert Settings.current() == %{profile: "big", temperature: nil, max_tool_rounds: 6}
    end

    test "an optional round override applies only at boot and leaves saved settings intact" do
      saved = %{profile: "small", temperature: nil, max_tool_rounds: 6}
      :ok = Settings.save(saved)
      System.put_env("LLM_MAX_TOOL_ROUNDS", "12")
      Settings.apply(Settings.load(), boot?: true)
      assert Settings.max_tool_rounds() == 12
      assert Settings.load() == saved
      Settings.apply(saved)
      assert Settings.max_tool_rounds() == 6
      System.put_env("LLM_MAX_TOOL_ROUNDS", "99")
      Settings.apply(saved, boot?: true)
      assert Settings.max_tool_rounds() == 6
    end

    test "LLM_PROFILE wins over the saved profile only at boot" do
      System.put_env("LLM_PROFILE", "big")

      Settings.apply(%{profile: "small", temperature: nil, max_tool_rounds: 6}, boot?: true)
      assert Profiles.current() == "big"

      Settings.apply(%{profile: "small", temperature: nil, max_tool_rounds: 6})
      assert Profiles.current() == "small"
    end
  end

  describe "update/1" do
    test "saves, applies and says when llama-server needs a restart", %{path: path} do
      assert {:ok, settings, %{restart_required?: true}} =
               Settings.update(%{
                 "profile" => "big",
                 "temperature" => "",
                 "max_tool_rounds" => "4"
               })

      assert settings == %{profile: "big", temperature: nil, max_tool_rounds: 4}
      assert Profiles.current() == "big"
      assert path |> File.read!() |> Jason.decode!() |> Map.get("profile") == "big"

      assert {:ok, _settings, %{restart_required?: false}} =
               Settings.update(%{
                 "profile" => "big",
                 "temperature" => "0.5",
                 "max_tool_rounds" => "4"
               })
    end

    test "invalid input changes nothing", %{path: path} do
      assert {:error, %{profile: _}} = Settings.update(%{"profile" => "huge"})

      refute File.exists?(path)
      assert Profiles.current() == "small"
    end
  end
end
