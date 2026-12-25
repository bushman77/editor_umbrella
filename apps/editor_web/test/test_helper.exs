# :slow_index tests index this umbrella for real; run them with
# `mix test --include slow_index`.
ExUnit.start(exclude: [:slow_index])
Ecto.Adapters.SQL.Sandbox.mode(Editor.Repo, :manual)
