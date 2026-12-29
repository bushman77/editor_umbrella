defmodule SpaceNova.Story.GroundsideTest do
  use ExUnit.Case, async: true
  alias SpaceNova.Story.Groundside

  defp event(type, attrs \\ %{}), do: Map.merge(%{pilot_id: 1, type: type}, attrs)

  defp next(progress, type, attrs \\ %{}) do
    {:ok, updated, _effects} = Groundside.apply(progress, event(type, attrs))
    updated
  end

  test "only explicitly marked new pilots enter a commissioned Groundside" do
    assert Groundside.entry_path(%{}) == :legacy
    assert Groundside.entry_path(%{prologue_exists: true, new_pilot_cohort: true,
      groundside_enabled: true, commissioned: true}) == :legacy
    assert Groundside.entry_path(%{new_pilot_cohort: true, groundside_enabled: true,
      commissioned: false}) == :legacy
    assert Groundside.entry_path(%{new_pilot_cohort: true, groundside_enabled: true,
      commissioned: true}) == :groundside
    assert Groundside.entry_path(%{new_pilot_cohort: true, groundside_started: true}) ==
      :groundside_recovery
    assert Groundside.entry_path(%{groundside_complete: true}) == :first_run
  end

  test "ordered verified events lead to orbit, not flight control input" do
    initial = Groundside.new(1)
    assert :ignore = Groundside.apply(initial, event(:yard_reached, %{commissioned: true}))
    assert :ignore = Groundside.apply(initial, %{type: :accept_take_the_hull, pilot_id: 2})

    progress =
      initial
      |> next(:accept_take_the_hull)
      |> next(:yard_reached, %{commissioned: true})
      |> next(:equipment_drawn, %{suit_equipped: true, cutter_held: true})
      |> next(:drive_surveyed, %{evidence_id: "drive_specification_plate", persisted: true})
      |> next(:accept_source_the_alloy)
      |> next(:seam_reached, %{commissioned: true})
      |> next(:ore_extracted, %{persisted: true, sufficient: true})
      |> next(:alloy_refined, %{settled: true, sufficient: true})
      |> next(:accept_make_it_fly)
      |> next(:drive_researched, %{validated: true, prerequisites_complete: true})

    assert progress.step == 6
    assert :ignore = Groundside.apply(progress, event(:yard_signoff, %{hull_id: "hull", verified: true}))
    assert {:ok, fabricated, [{:receipt, "sol.groundside:first_fabrication"}]} =
      Groundside.apply(progress, event(:drive_fabricated, %{settled: true, component_id: "part"}))
    assert :ignore = Groundside.apply(fabricated, event(:drive_fabricated, %{settled: true, component_id: "part"}))

    fitted = next(fabricated, :drive_fitted, %{component_id: "part", hull_id: "hull", verified: true})

    assert {:ok, signed, [{:release_hull_and_berth, "hull", "sol.groundside:airworthy"}]} =
      Groundside.apply(fitted, event(:yard_signoff, %{hull_id: "hull", verified: true}))

    assert signed.step == 7
    assert :ignore = Groundside.apply(signed, event(:flight_controls))
    assert :ignore = Groundside.apply(signed, event(:orbital_flight_confirmed,
      %{hull_id: "wrong", airworthy_receipt: true, owns_hull: true, in_orbit: true}))

    completed = next(signed, :orbital_flight_confirmed,
      %{hull_id: "hull", airworthy_receipt: true, owns_hull: true, in_orbit: true})
    assert completed.step == Groundside.complete_step()
    assert :ignore = Groundside.apply(completed, event(:pause))
  end

  test "pause does not complete or bypass the chapter" do
    progress = Groundside.new(1) |> next(:pause)
    assert progress.skipped
    assert :ignore = Groundside.apply(progress, event(:accept_take_the_hull))
    resumed = next(progress, :resume)
    assert resumed.step == 1
    refute resumed.skipped
  end
end
