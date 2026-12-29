# Groundside benchmark v1

This is a short-answer source-reading test for the editor tool loop. It measures answer correctness, observed citation coverage, detection of deliberate defects, false alarms on paired clean examples, elapsed time and reported USD per passing case. It does not measure whether the full SpaceNova game works, nor does it grade open-ended prose.

## Source boundary

The fixtures come from [bushman77/SpaceNova](https://github.com/bushman77/SpaceNova/tree/groundside-gateway-crew), branch `groundside-gateway-crew`. The Git blob IDs below pin the content even when that branch changes.

| File | Git blob ID |
|---|---|
| groundside.ex | `7ccc3fb0e9a4926e45fe1df4a914bccba30c390a` |
| groundside_test.exs | `410d33b4f7fa8c2efd037538157dab73dc4cd4fb` |
| story.ex | `cf361e22d10420c1201b49d8f411ab5c2a280255` |

The committed module uses `:equipment_drawn` at step 2. A local copy using `:tools_crafted` is a different revision. No answer here establishes what that local revision does. The reported dialogue, attribute propagation and hull-release issues from the local review are excluded pending inspection of that exact source.

## Run from the editor umbrella

```bash
mix test
mix agent.benchmark --suite spacenova --workspace ~/SpaceNova
```

The default command checks the pinned sources, each case and scorer controls without making inference requests. The workspace option compares local file hashes without sending files. An unavailable or different file never replaces the pinned fixtures.

To run one live case with the currently selected backend, then the whole suite if desired, use these separate commands. Venice runs send fixture material and may cost money.

```bash
mix agent.benchmark --live --question groundside_008
mix agent.benchmark --live --all --limit-cents 25
```

The threshold is checked between requests. An in-flight request can exceed it. The suite stops when Venice pricing is missing. A missing price or zero passes leaves cost per pass undefined. Each report is saved in the current directory with a unique timestamp, or choose a fresh filename with `--output`. The task returns a failure status if any selected case fails or is skipped. Keep partial reports for diagnosis and compare complete runs with matching configuration.

## How the score works

Each case gets its own temporary workspace containing only three source files. The benchmark calls the editor tool loop directly with six tool rounds and a restricted read-only tool list. It excludes normal conversation history, the answer key, and the full editor project index. A fresh root isolates previous source memories. This is a cold-read baseline.

A correct answer without observed citations earns no pass. The strict two-line format requires a short value and one decisive file:line per evidence group. Every reference must have appeared in a file page presented to the model, and must be within a listed anchor range. The scorer accepts one line from each listed range. Ranges are curated grading anchors and do not exhaust every possible legitimate citation.

Total reported cost divided by passing cases includes failed attempts. A control answered yes is a false alarm. Invalid responses are reported separately. Cases 021–025 contain artificial, single-line mutations in temporary copies. Their corresponding control cases show the pristine implementation. Five pairs are an initial diagnostic, too few to establish a reliable 95% defect detection rate.

## Answer key

| ID | Question | Expected | Required evidence |
|---|---|---|---|
| groundside_001 | What exact chapter ID does Groundside.chapter/0 expose? Return the ID. | `sol.groundside` | groundside.ex:12, groundside.ex:17 |
| groundside_002 | What is the numerical value returned by Groundside.complete_step/0? | `8` | groundside.ex:13, groundside.ex:18 |
| groundside_003 | Which public Groundside function chooses between pilot cohorts? Return name/arity. | `entry_path/1` | groundside.ex:30–39 |
| groundside_004 | Which private Groundside function implements step-specific event matching? Return name/arity. | `transition/2` | groundside.ex:53–57 |
| groundside_005 | Which private Story function converts a persisted progress row into the map for a chapter event, including its chapter? Return name/arity. | `chapter_progress/1` | story.ex:316 |
| groundside_006 | What does entry_path return for an existing prologue even when new pilot, enabled and commissioned are all true? Give the atom. Cite implementation and test. | `legacy` | groundside.ex:30, groundside_test.exs:14–15 |
| groundside_007 | A new pilot has already started Groundside, but it is disabled and no other routing condition applies. Which path atom results? Cite implementation and test. | `groundside_recovery` | groundside.ex:36–37, groundside_test.exs:20–21 |
| groundside_008 | What exact event type atom marks step 2 before the survey in this version? Cite both transition and ordered test. | `equipment_drawn` | groundside.ex:61–62, groundside_test.exs:34 |
| groundside_009 | After fabrication, which event type atom binds the matching component to a verified hull? | `drive_fitted` | groundside.ex:101–102 |
| groundside_010 | Which atom names the orbital completion event? Cite its transition and the successful test event. | `orbital_flight_confirmed` | groundside.ex:118, groundside_test.exs:59 |
| groundside_011 | What SQL locking clause appears in Story.lock!/1 for prologue progress? Return just the two words. | `FOR UPDATE` | story.ex:369 |
| groundside_012 | Which player and reward columns form the story credits insert conflict target? Return comma-separated names in source order. | `user_id,reward_id` | story.ex:467 |
| groundside_013 | Which progress map key records per-step timestamps on step changes? Return just its name. | `step_times` | story.ex:387–388 |
| groundside_014 | What exact receipt identifier is emitted for first fabrication? Cite both the constant and the emit site. | `sol.groundside:first_fabrication` | groundside.ex:15, groundside.ex:97 |
| groundside_015 | What effect tuple tag is emitted on verified yard sign-off? Cite the transition and the matching test assertion. | `release_hull_and_berth` | groundside.ex:114, groundside_test.exs:51 |
| groundside_016 | Which module does Story.apply_chapter_event/3 invoke for transitions in this snapshot? Return only its last module segment. | `LeakedRoutes` | story.ex:305 |
| groundside_017 | Which module's dialogue does Story.talk/3 explicitly call? Return only its last module segment. | `Prologue` | story.ex:324 |
| groundside_018 | Which chapter-specific recording function receives tagged leaked_routes events in Story.record/3? Return name/arity. | `record_leaked_routes/2` | story.ex:108–109 |
| groundside_019 | When Story.progress/1 finds an eligible pilot without a Leaked Routes row, which local variable does that case return? | `prologue` | story.ex:44 |
| groundside_020 | For an effect with no specialized Story.db_effect!/2 clause, what atom does its fallback return? | `ok` | story.ex:483 |
| groundside_021 | Requirement: the fallback entry path must be legacy. Does the final entry_path clause violate this? Return yes or no. | `yes` | groundside.ex:39 |
| groundside_022 | Requirement: the yard transition to step 2 must require commissioned true. Does its event pattern violate this? Return yes or no. | `yes` | groundside.ex:57 |
| groundside_023 | Requirement: refining must be settled. Does the alloy_refined transition match the wrong settled value? Return yes or no. | `yes` | groundside.ex:80 |
| groundside_024 | Requirement: confirmed orbital flight must require ownership. Does the ownership pattern violate this? Return yes or no. | `yes` | groundside.ex:119 |
| groundside_025 | Requirement: duplicate story credit inserts must leave the prior reward alone. Is the configured conflict action wrong? Return yes or no. | `yes` | story.ex:466 |
| groundside_021_control | Requirement: the fallback entry path must be legacy. Does the final entry_path clause violate this? Return yes or no. | `no` | groundside.ex:39 |
| groundside_022_control | Requirement: the yard transition to step 2 must require commissioned true. Does its event pattern violate this? Return yes or no. | `no` | groundside.ex:57 |
| groundside_023_control | Requirement: refining must be settled. Does the alloy_refined transition match the wrong settled value? Return yes or no. | `no` | groundside.ex:80 |
| groundside_024_control | Requirement: confirmed orbital flight must require ownership. Does the ownership pattern violate this? Return yes or no. | `no` | groundside.ex:119 |
| groundside_025_control | Requirement: duplicate story credit inserts must leave the prior reward alone. Is the configured conflict action wrong? Return yes or no. | `no` | story.ex:466 |
