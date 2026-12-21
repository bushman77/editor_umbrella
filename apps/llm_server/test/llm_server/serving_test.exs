defmodule LlmServer.ServingTest do
  # Covers the parts of the serving that need no model: stop-sequence
  # handling and the status a missing process reports.
  use ExUnit.Case, async: true

  doctest LlmServer.Serving

  alias LlmServer.Serving

  # Holding text back re-chunks the stream, so what matters is the text the
  # caller ends up with, not where the chunk boundaries fall.
  defp text(chunks, stops) do
    chunks |> Serving.stop_at(stops) |> Enum.join()
  end

  describe "stop_at/2" do
    test "passes chunks straight through when there are no stop sequences" do
      assert ["a", "b"] |> Serving.stop_at([]) |> Enum.to_list() == ["a", "b"]
    end

    test "ends the stream at a stop sequence inside one chunk" do
      assert text(["answer ", "done --- Final", " more"], ["--- Final"]) == "answer done "
    end

    test "never emits half a stop sequence that straddles two chunks" do
      assert text(["answer --- Fin", "al and more", "never"], ["--- Final"]) == "answer "
    end

    test "stops on whichever sequence comes first" do
      assert text(["text ✅✅✅ tail"], ["✅✅✅", "--- Final"]) == "text "
    end

    test "leaves a stream that never hits a stop sequence alone" do
      assert text(["all", " good"], ["--- Final"]) == "all good"
    end

    test "flushes held-back text when the stream ends" do
      # "--- Fin" is a prefix of the stop sequence, so it is held back until
      # the source runs out and then released.
      assert text(["done --- Fin"], ["--- Final"]) == "done --- Fin"
    end

    test "halts instead of draining an endless source" do
      stream = Stream.cycle(["tick ", "--- Final "])

      assert stream |> Serving.stop_at(["--- Final"]) |> Enum.join() == "tick "
    end
  end

  describe "xla_flags/2" do
    # The three ordinary cases are the doctested examples above.
    test "treats an empty environment variable as unset" do
      assert Serving.xla_flags("", "/tmp/cache") ==
               "--xla_gpu_per_fusion_autotune_cache_dir=/tmp/cache"
    end
  end

  describe "status/0" do
    test "reports :not_started rather than raising when the process is down" do
      refute Process.whereis(Serving)

      status = Serving.status()

      refute status.ready?
      assert status.error == :not_started
      assert is_binary(status.model_id)
    end
  end
end
