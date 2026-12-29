defmodule Llm.ReplayTest do
  use ExUnit.Case, async: true
  alias Llm.Evaluation.{Groundside, Replay}

  test "replay is bounded by captured rows, preserves abstentions and rejects stale fixtures" do
    {files, cases} = Groundside.load!()

    for {id, n, dest, answer} <- [
          {"004", 48, 53, "transition/2"},
          {"018", 112, 109, "record_leaked_routes/2"},
          {"022", 58, 57, "yes"},
          {"024_control", 117, 119, "no"}
        ] do
      q = Enum.find(cases, &(&1["id"] == "groundside_" <> id))
      snapshot = Groundside.materialize(files, q)
      [path, _, _] = hd(q["refs"])
      data = Replay.rows(snapshot)

      row = %{
        "id" => q["id"],
        "answer" => answer,
        "citations" => ["#{path}:#{n}"],
        "status" => "answered",
        "correct" => true,
        "passed" => false
      }

      run = fn rows ->
        capture = Replay.capture(snapshot, rows) |> Jason.encode!() |> Jason.decode!()
        Replay.run(files, cases, %{"results" => [Map.put(row, "replay", capture)]}, false)
      end

      assert run.(data).candidate_passed == 1
      bad = %{"lines" => %{}, "digest" => "changed"}

      assert_raise ArgumentError, fn ->
        Replay.run(files, cases, %{"results" => [Map.put(row, "replay", bad)]}, false)
      end

      assert run.(Map.delete(data, {path, dest})).candidate_passed == 0
      assert_raise ArgumentError, fn -> Replay.run(files, cases, %{"results" => [row]}, false) end
    end

    row = %{
      "id" => "groundside_008",
      "answer" => "UNKNOWN",
      "citations" => ["NONE"],
      "status" => "answered",
      "correct" => false,
      "passed" => false
    }

    assert Replay.run(files, cases, %{"results" => [row]}, true).candidate_passed == 0
  end
end
