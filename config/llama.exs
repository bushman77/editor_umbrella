import Config

# -----------------------------------------------------------------------------
# Local llama.cpp configuration
# -----------------------------------------------------------------------------
#
# This file owns all local LLM runtime configuration for editor_umbrella.
# llama-server is started and monitored by Llm.Application -> Llm.LlamaServer.
#
# Switch models without editing this file:
#
#     LLM_PROFILE=qwen3.6-35b mix phx.server
#
# Hardware target: RTX 3060 6 GB + 16 GB system RAM.
#
# Inference backend:
#
#     config :llm, backend: :http   # default: external llama-server over HTTP
#     config :llm, backend: :cpp    # in-process LlamaCppEx NIFs
#
# :cpp needs LLM_CPP_BACKEND=1 mix deps.get (it builds C++ NIFs, so it is
# opt-in and absent by default) and OTP 26+ for the
# precompiled NIFs. It has no vision support, so Llm.backend/0 falls back to
# :http automatically for any profile with an mmproj -- screenshot
# investigation keeps working rather than silently losing the projector.
# It also cannot take stop sequences, so loop-stopping relies on
# Llm.ModelOutput.collapse_repetition/1 cleaning up after the fact.
# -----------------------------------------------------------------------------

# presence_penalty: Qwen suggests 0-2 to stop endless repetition. Without it
# the 4B model can finish an answer and then loop on "Final Answer ✅ ✅ ✅"
# until max_tokens. Raise toward 1.5 if loops persist; too high can make it
# avoid repeating identifiers it legitimately needs.
profiles = %{
  # PTQ1_0 uses PrismML's CUDA build. Leave room for editor tools and source
  # alongside the answer, with partial GPU offload for the 6 GB laptop.
  "bonsai-2.5-27b-8k" => %{
    name: "Ternary-Bonsai-2.5-27B-PTQ1_0",
    path: "~/models/Ternary-Bonsai-2.5-27B-PTQ1_0.gguf",
    mmproj: "~/models/Ternary-Bonsai-2.5-27B-mmproj-Q8_0.gguf",
    llama_dir: "~/opt/bonsai",
    llama_server_path: "bin/llama-server",
    bundled_libs: true,
    gpu_layers: 48,
    context_size: 8_192,
    max_tokens: 2_048,
    micro_batch_size: 256,
    sampling: [temperature: 1.0, top_p: 0.95, top_k: 20, min_p: 0.0, presence_penalty: 0.0],
    # This template preserves reasoning by default and llama-server says so at
    # boot. With tool_choice="required" the model spent an entire max_tokens
    # budget on reasoning_content and emitted no tool call, which Llm.Client
    # reports as {:reasoning_only, "length"} -- 3,072 tokens and seven minutes
    # for nothing. Thinking is off here for the same reason it is off for
    # qwen3.6-35b: reasoning must not eat the ToolLoop's output budget.
    #
    # --no-reasoning-preserve is the flag llama-server itself suggests. It only
    # stops reasoning carrying across turns, so it cannot fix a first-round
    # overrun on its own; it is here to keep later rounds clean.
    extra_args: [
      "--threads",
      "8",
      "--chat-template-kwargs",
      ~s({"enable_thinking":false}),
      "--no-reasoning-preserve"
    ]
  },

  # Small dense non-thinking model. Fits entirely in 6 GB VRAM.
  "qwen3-4b" => %{
    name: "Qwen/Qwen3-4B-Instruct-2507",
    path: "~/models/qwen3-4b-instruct-2507/Qwen_Qwen3-4B-Instruct-2507-Q5_K_M.gguf",
    context_size: 49_152,
    max_tokens: 16_384,
    micro_batch_size: 512,
    sampling: [temperature: 0.7, top_p: 0.8, top_k: 20, min_p: 0.0, presence_penalty: 1.0],
    extra_args: []
  },

  # Same model with a quantized KV cache, for benchmarking (not the default).
  # At 49,152 tokens the f16 cache alone is ~6.75 GiB, more than a 6 GB card,
  # so llama.cpp keeps much of the work on the CPU. q8_0 halves the cache
  # (~3.4 GiB, close to lossless); q4_0 quarters it (~1.7 GiB, small quality
  # loss, most visible on long-context recall). Both need --flash-attn on.
  "qwen3-4b-kv-q8" => %{
    name: "Qwen/Qwen3-4B-Instruct-2507",
    path: "~/models/qwen3-4b-instruct-2507/Qwen_Qwen3-4B-Instruct-2507-Q5_K_M.gguf",
    context_size: 49_152,
    max_tokens: 16_384,
    micro_batch_size: 512,
    sampling: [temperature: 0.7, top_p: 0.8, top_k: 20, min_p: 0.0, presence_penalty: 1.0],
    extra_args: ["--cache-type-k", "q8_0", "--cache-type-v", "q8_0"]
  },
  "qwen3-4b-kv-q4" => %{
    name: "Qwen/Qwen3-4B-Instruct-2507",
    path: "~/models/qwen3-4b-instruct-2507/Qwen_Qwen3-4B-Instruct-2507-Q5_K_M.gguf",
    context_size: 49_152,
    max_tokens: 16_384,
    micro_batch_size: 512,
    sampling: [temperature: 0.7, top_p: 0.8, top_k: 20, min_p: 0.0, presence_penalty: 1.0],
    extra_args: ["--cache-type-k", "q4_0", "--cache-type-v", "q4_0"]
  },

  # 35B MoE (3B active). Experts spill to system RAM; thinking disabled so
  # reasoning tokens don't eat the ToolLoop's max_tokens budget.
  #
  # Only ~1 in 4 layers uses full attention, so the KV cache stays small and
  # 32k context is affordable. Prompt and tool-result budgets are derived
  # from context_size (see Llm.Budget). If llama-server fails to allocate,
  # drop to 24_576 before touching --n-cpu-moe.
  #
  # --n-cpu-moe N keeps the experts of the first N layers on the CPU. Lower it
  # until VRAM is nearly full (watch nvidia-smi) for more speed.
  "qwen3.6-35b" => %{
    name: "Qwen/Qwen3.6-35B-A3B",
    path: "~/models/Qwen3.6-35B-A3B-IQ3_S.gguf",
    context_size: 32_768,
    max_tokens: 4_096,
    micro_batch_size: 256,
    sampling: [temperature: 0.7, top_p: 0.8, top_k: 20, min_p: 0.0, presence_penalty: 1.0],
    extra_args: [
      "--n-cpu-moe",
      "30",
      "--cache-type-k",
      "q8_0",
      "--cache-type-v",
      "q8_0",
      "--chat-template-kwargs",
      ~s({"enable_thinking":false})
    ]
  },

  # --- Added profiles --------------------------------------------------------

  # Llama 2 architecture merge (Gryphe/MythoMax-L2-13B). 7.9 GB at Q4_K_M
  # does not fit in 6 GB VRAM, so 24 of 40 layers go to the GPU and the
  # rest stay on CPU. Llama 2's native context is 4K; going higher needs
  # RoPE scaling which llama-server applies automatically but quality
  # degrades. --chat-template llama2 forces the correct template since
  # GGUF merges sometimes omit it. --repeat-penalty 1.1 replaces Qwen's
  # presence_penalty; Llama 2 rambles without it.
  "mythomax-13b" => %{
    name: "Gryphe/MythoMax-L2-13B",
    path: "~/models/mythomax-l2-13b.Q4_K_M.gguf",
    gpu_layers: 24,
    context_size: 4_096,
    max_tokens: 1_024,
    micro_batch_size: 256,
    sampling: [temperature: 0.8, top_p: 0.95, top_k: 40, min_p: 0.0, presence_penalty: 0.0],
    extra_args: ["--chat-template", "llama2", "--repeat-penalty", "1.1"]
  },

  # Tiny model for quick tests. 491 MB fits entirely in VRAM with room
  # for a 32K KV cache. Not a reasoning model, so no thinking flags.
  "qwen2.5-0.5b" => %{
    name: "Qwen/Qwen2.5-0.5B-Instruct",
    path: "~/models/Qwen2.5-0.5B-Instruct-Q4_K_M.gguf",
    context_size: 32_768,
    max_tokens: 2_048,
    micro_batch_size: 512,
    sampling: [temperature: 0.7, top_p: 0.8, top_k: 20, min_p: 0.0, presence_penalty: 1.0],
    extra_args: []
  },

  # Small dense model at Q6_K (higher quality than Q4). 2.5 GB model
  # leaves ~3.5 GB for the KV cache, enough for 16K at f16. Qwen2.5
  # supports 32K natively but 16K keeps the cache in VRAM on this card.
  "qwen2.5-3b" => %{
    name: "Qwen/Qwen2.5-3B-Instruct",
    path: "~/models/Qwen2.5-3B-Instruct-Q6_K.gguf",
    context_size: 16_384,
    max_tokens: 4_096,
    micro_batch_size: 512,
    sampling: [temperature: 0.7, top_p: 0.8, top_k: 20, min_p: 0.0, presence_penalty: 1.0],
    extra_args: []
  },

  # Coding specialist. 4.7 GB at Q4_K_M leaves ~1.3 GB for KV cache,
  # so q8_0 quantization is needed for 16K context. Drop to 8_192 if
  # llama-server fails to allocate.
  "qwen2.5-coder-7b" => %{
    name: "Qwen/Qwen2.5-Coder-7B-Instruct",
    path: "~/models/qwen2.5-coder/Qwen2.5-Coder-7B-Instruct-Q4_K_M.gguf",
    context_size: 16_384,
    max_tokens: 4_096,
    micro_batch_size: 512,
    sampling: [temperature: 0.7, top_p: 0.8, top_k: 20, min_p: 0.0, presence_penalty: 1.0],
    extra_args: ["--cache-type-k", "q8_0", "--cache-type-v", "q8_0"]
  },

  # Qwen3-8B dense reasoning model. 5 GB at Q4_K_M is tight on 6 GB VRAM;
  # q8_0 KV cache keeps 16K context affordable. Thinking disabled for the
  # same reason as qwen3-4b and qwen3.6-35b: reasoning tokens must not eat
  # the ToolLoop's max_tokens budget.
  "qwen3-8b" => %{
    name: "Qwen/Qwen3-8B",
    path: "~/models/qwen3-8b/Qwen3-8B-Q4_K_M.gguf",
    context_size: 16_384,
    max_tokens: 4_096,
    micro_batch_size: 256,
    sampling: [temperature: 0.7, top_p: 0.8, top_k: 20, min_p: 0.0, presence_penalty: 1.0],
    extra_args: [
      "--cache-type-k",
      "q8_0",
      "--cache-type-v",
      "q8_0",
      "--chat-template-kwargs",
      ~s({"enable_thinking":false}),
      "--no-reasoning-preserve"
    ]
  }
}

# Keep the original profile as a fallback on memory-constrained laptops.
bonsai = profiles["bonsai-2.5-27b-8k"]

profiles =
  Map.put(profiles, "bonsai-2.5-27b", %{
    bonsai
    | context_size: 16_384,
      max_tokens: 3_072,
      extra_args: bonsai.extra_args ++ ["--cache-type-k", "q8_0", "--cache-type-v", "q8_0"]
  })

profiles =
  Map.merge(profiles, %{
    "venice-qwen-4-35b" => %{
      name: "qwen-4-35b-a3b",
      backend: :venice,
      context_size: 131_072,
      max_tokens: 8_192,
      sampling: [temperature: 0.7, top_p: 0.8, top_k: 20, min_p: 0.0, presence_penalty: 1.0],
      extra_args: []
    }
  })

# Include the stock runtime in every profile so switching away from a
# bundled build restores the same executable and flags as a fresh boot.
runtime_defaults = %{
  llama_dir: "~/llama.cpp",
  llama_server_path: "build/bin/llama-server",
  bundled_libs: false,
  gpu_layers: "auto"
}

profiles = Map.new(profiles, fn {key, spec} -> {key, Map.merge(runtime_defaults, spec)} end)

# bonsai-2.5-27b is the default: 16K of context with a q8_0 KV cache, which
# leaves room for the index tools to work across files while reasoning well
# enough to say something useful about what they turn up. qwen3-4b has a far
# larger window but, at 4B, answers an impact question from names and specs
# rather than from the code. Use bonsai-2.5-27b-8k on a tighter GPU and
# qwen3-4b for quick single-file questions.
profile_key = System.get_env("LLM_PROFILE", "bonsai-2.5-27b")

profile =
  Map.get(profiles, profile_key) ||
    raise "Unknown LLM_PROFILE #{inspect(profile_key)}. " <>
            "Available: #{profiles |> Map.keys() |> Enum.join(", ")}"

config :llm,
  enabled: true,
  profile: profile_key,
  # All profiles, so the settings menu can switch between them at runtime.
  # The choice is saved in ~/.config/editor_umbrella/llm_settings.json and
  # wins over the default above; LLM_PROFILE, when set, still wins at boot.
  profiles: profiles,

  # --- Model -----------------------------------------------------------------
  # model_name is sent in /v1/chat/completions payloads; alias is the
  # llama-server --alias. Both derive from the profile so they can't drift.
  model_name: profile.name,
  alias: profile.name,
  model: profile.path,

  # --- llama.cpp runtime -----------------------------------------------------
  llama_dir: profile.llama_dir,
  llama_server_path: profile.llama_server_path,
  bundled_libs: profile.bundled_libs,
  host: "127.0.0.1",
  port: 8000,

  # --- llama-server flags ----------------------------------------------------
  flash_attention: "on",
  gpu_layers: profile.gpu_layers,
  parallel_slots: 1,
  context_size: profile.context_size,
  max_tokens: profile.max_tokens,
  batch_size: 2_048,
  micro_batch_size: profile.micro_batch_size,
  # Appended verbatim to the llama-server argv.
  extra_args: profile.extra_args,

  # --- Default request sampling ----------------------------------------------
  # Merged under per-call opts in Llm.Client (per-call opts win).
  sampling: profile.sampling,

  # --- Startup / readiness ---------------------------------------------------
  startup_wait_ms: 30_000,
  poll_interval_ms: 500,
  tcp_connect_timeout_ms: 1_000,

  # --- Req client ------------------------------------------------------------
  client_receive_timeout: :infinity,
  client_connect_timeout_ms: 5_000
