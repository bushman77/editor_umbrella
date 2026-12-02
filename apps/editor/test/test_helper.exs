# :sunracer tests index a real SunRacer checkout (read-only) named by
# SUNRACER_PATH; run them with `mix test --include sunracer`.
ExUnit.start(exclude: [:sunracer])
Ecto.Adapters.SQL.Sandbox.mode(Editor.Repo, :manual)
