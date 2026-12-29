defmodule EditorWeb.LlmModesTest do
  use ExUnit.Case, async: true

  alias EditorWeb.{EditorLive, EditorLlm}

  test "only explicit implement mode grants trusted policy" do
    for mode <- [nil, "unknown", "investigate"] do
      assert {:read_only, "inspect"} = EditorLlm.mode_request(mode, "inspect")
    end

    assert {:read_only, plan} = EditorLlm.mode_request("plan", "upgrade")
    assert plan =~ "implementation plan"
    assert plan =~ "upgrade"
    assert {:trusted, "edit"} = EditorLlm.mode_request("implement", "edit")
  end

  test "stale progress and mode changes during a run are ignored" do
    ref = make_ref()

    socket =
      Phoenix.Component.assign(%Phoenix.LiveView.Socket{},
        llm_run_ref: ref,
        llm_stats: %{mode: "plan"},
        llm_loading?: true,
        llm_mode: "plan"
      )

    assert {:noreply, ^socket} =
             EditorLive.handle_info({:llm_progress, make_ref(), %{calls: 99}}, socket)

    assert {:noreply, ^socket} =
             EditorLive.handle_event("llm_mode", %{"mode" => "implement"}, socket)

    assert {:noreply, next} = EditorLive.handle_info({:llm_progress, ref, %{calls: 2}}, socket)
    assert next.assigns.llm_stats == %{mode: "plan", calls: 2}
  end
end
