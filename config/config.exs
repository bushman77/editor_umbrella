# This file is responsible for configuring your umbrella
# and **all applications** and their dependencies with the
# help of the Config module.
#
# Note that all applications in your umbrella share the
# same configuration and dependencies, which is why they
# all use the same configuration file. If you want different
# configurations or dependencies per app, it is best to
# move said applications out of the umbrella.
import Config
import_config "llama.exs"

# Configure Mix tasks and generators
config :editor,
  ecto_repos: [Editor.Repo],
  formatter_command: ["mix", "format"]

# The llm app reads the persistent project index through this module
# (Llm.ProjectIndex behaviour); llm itself has no database dependency.
config :llm, project_index: Editor.ProjectIndex

# Local embeddings are disabled by default; repository text is never sent to
# a remote embedding service unless a future provider is explicitly selected.
config :llm, :embeddings,
  enabled: System.get_env("LLM_EMBEDDINGS") in ["1", "true"],
  provider: System.get_env("LLM_EMBEDDING_PROVIDER", "llama_cpp"),
  host: System.get_env("LLM_EMBEDDING_HOST", "127.0.0.1"),
  port: String.to_integer(System.get_env("LLM_EMBEDDING_PORT", "8091")),
  model: System.get_env("LLM_EMBEDDING_MODEL", "jina-embeddings-v2-base-code"),
  dimensions: String.to_integer(System.get_env("LLM_EMBEDDING_DIMENSIONS", "768")),
  threads: String.to_integer(System.get_env("LLM_EMBEDDING_THREADS", "4")),
  gpu_layers: String.to_integer(System.get_env("LLM_EMBEDDING_GPU_LAYERS", "0")),
  concurrency: String.to_integer(System.get_env("LLM_EMBEDDING_CONCURRENCY", "2")),
  batch_size: String.to_integer(System.get_env("LLM_EMBEDDING_BATCH_SIZE", "16")),
  timeout: String.to_integer(System.get_env("LLM_EMBEDDING_TIMEOUT", "30000"))

# Give the VRAM back after every Ask instead of holding the model between
# questions. llama-server already starts on the first request rather than at
# boot, so the editor runs with an idle GPU until you ask something, and goes
# back to idle when the answer lands.
#
# The cost is a reload per question -- a few seconds, and llama-server's prefix
# cache is gone, so a follow-up reprocesses its whole prompt instead of reusing
# it. Set this to false to keep the model warm between questions instead.
config :llm, stop_after_request: true

# Configures the mailer
#
# By default it uses the "Local" adapter which stores the emails
# locally. You can see the emails in your browser, at "/dev/mailbox".
#
# For production it's recommended to configure a different adapter
# at the `config/runtime.exs`.
config :editor, Editor.Mailer, adapter: Swoosh.Adapters.Local

config :editor_web,
  ecto_repos: [Editor.Repo],
  generators: [context_app: :editor]

# Configures the endpoint
config :editor_web, EditorWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: EditorWeb.ErrorHTML, json: EditorWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Editor.PubSub,
  live_view: [signing_salt: "qQ6cTzqn"]

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  editor_web: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../apps/editor_web/assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.1.7",
  editor_web: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("../apps/editor_web", __DIR__)
  ]

# Configures Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
