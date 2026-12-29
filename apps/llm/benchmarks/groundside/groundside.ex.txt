defmodule SpaceNova.Story.Groundside do
  @moduledoc """
  Pure, non-activated opening chapter for new pilots. Events are emitted only
  after the owning server component confirms an action. This module grants
  nothing itself; a future persistence adapter must commit effects and state
  in one transaction and verify flight against the actual released hull.

  Seven active steps, completion at eight (within the existing 1..10 database
  constraint). First Run's identifiers, steps and reward are untouched.
  """

  @chapter "sol.groundside"
  @complete 8
  @airworthy "sol.groundside:airworthy"
  @fabrication "sol.groundside:first_fabrication"

  def chapter, do: @chapter
  def complete_step, do: @complete
  def airworthy_reward, do: @airworthy
  def fabrication_reward, do: @fabrication

  def new(pilot_id) when is_integer(pilot_id) and pilot_id > 0,
    do: %{chapter: @chapter, pilot_id: pilot_id, step: 1, flags: %{}, skipped: false}

  @doc """
  Default to the legacy path. A future registration service must explicitly
  mark new cohorts; an absent prologue row alone is not evidence of a new
  account. A pilot who has ever started First Run is always grandfathered.
  """
  def entry_path(%{prologue_exists: true}), do: :legacy
  def entry_path(%{groundside_complete: true}), do: :first_run

  def entry_path(%{new_pilot_cohort: true, groundside_enabled: true, commissioned: true}),
    do: :groundside

  def entry_path(%{new_pilot_cohort: true, groundside_started: true}),
    do: :groundside_recovery

  def entry_path(_), do: :legacy

  def apply(%{chapter: @chapter, pilot_id: pilot_id} = progress, %{pilot_id: pilot_id} = event) do
    cond do
      progress.step == @complete -> :ignore
      event.type == :resume and progress.skipped -> {:ok, %{progress | skipped: false}, []}
      progress.skipped -> :ignore
      event.type == :pause -> {:ok, %{progress | skipped: true}, []}
      true -> transition(progress, event)
    end
  end

  def apply(_, _), do: :ignore

  defp transition(%{step: 1} = progress, %{type: :accept_take_the_hull}),
    do: mark(progress, "take_the_hull_accepted")

  defp transition(%{step: 1, flags: %{"take_the_hull_accepted" => true}} = progress,
         %{type: :yard_reached, commissioned: true}),
    do: advance(progress, 2)

  defp transition(%{step: 2} = progress,
         %{type: :equipment_drawn, suit_equipped: true, cutter_held: true}),
    do: mark(progress, "equipment_drawn")

  defp transition(%{step: 2, flags: %{"equipment_drawn" => true}} = progress,
         %{type: :drive_surveyed, evidence_id: "drive_specification_plate", persisted: true}),
    do: advance(progress, 3)

  defp transition(%{step: 3} = progress, %{type: :accept_source_the_alloy}),
    do: mark(progress, "source_the_alloy_accepted")

  defp transition(%{step: 3, flags: %{"source_the_alloy_accepted" => true}} = progress,
         %{type: :seam_reached, commissioned: true}),
    do: advance(progress, 4)

  defp transition(%{step: 4} = progress,
         %{type: :ore_extracted, persisted: true, sufficient: true}),
    do: mark(progress, "ore_extracted")

  defp transition(%{step: 4, flags: %{"ore_extracted" => true}} = progress,
         %{type: :alloy_refined, settled: true, sufficient: true}),
    do: advance(progress, 5)

  defp transition(%{step: 5} = progress, %{type: :accept_make_it_fly}),
    do: mark(progress, "make_it_fly_accepted")

  defp transition(%{step: 5, flags: %{"make_it_fly_accepted" => true}} = progress,
         %{type: :drive_researched, validated: true, prerequisites_complete: true}),
    do: advance(progress, 6)

  defp transition(%{step: 6, flags: flags} = progress,
         %{type: :drive_fabricated, settled: true, component_id: id})
       when is_binary(id) and byte_size(id) > 0 do
    if flags["component_id"] == id or flags["fitted"] == true do
      :ignore
    else
      updated = %{progress | flags: Map.put(flags, "component_id", id)}
      {:ok, updated, [{:receipt, @fabrication}]}
    end
  end

  defp transition(%{step: 6, flags: %{"component_id" => id}} = progress,
         %{type: :drive_fitted, component_id: id, hull_id: hull_id, verified: true})
       when is_binary(hull_id) and byte_size(hull_id) > 0 do
    if progress.flags["fitted"] == true do
      :ignore
    else
      flags = progress.flags |> Map.put("fitted", true) |> Map.put("hull_id", hull_id)
      {:ok, %{progress | flags: flags}, []}
    end
  end

  defp transition(%{step: 6, flags: %{"fitted" => true, "hull_id" => hull_id}} = progress,
         %{type: :yard_signoff, hull_id: hull_id, verified: true}) do
    {:ok, %{progress | step: 7}, [{:release_hull_and_berth, hull_id, @airworthy}]}
  end

  defp transition(%{step: 7, flags: %{"hull_id" => hull_id}} = progress,
         %{type: :orbital_flight_confirmed, hull_id: hull_id,
           airworthy_receipt: true, owns_hull: true, in_orbit: true}),
    do: advance(progress, @complete)

  defp transition(_, _), do: :ignore

  defp mark(%{flags: flags} = progress, key) do
    if flags[key] == true,
      do: :ignore,
      else: {:ok, %{progress | flags: Map.put(flags, key, true)}, []}
  end

  defp advance(progress, step), do: {:ok, %{progress | step: step}, []}
end
