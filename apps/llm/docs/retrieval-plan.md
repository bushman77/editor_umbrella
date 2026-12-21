# Plan: type-aware retrieval for the context pack

Status: not started. Written after the `axon_model` experiment so the
reasoning survives outside a chat log.

## The problem

`Llm.ContextPack.Builder` has a budget and more candidate snippets than
fit in it. `Llm.Budget` gives snippets about 30% of the variable share;
which snippets fill it is decided by `Llm.ContextPack.TermRetrieval`.

`TermRetrieval.score/2` is term overlap against `chunk.content`, with
stemming and term expansion. It is fast, it has no dependencies, and it
cannot know that *"how do I broadcast when a player joins"* and a
`handle_join/3` calling `Phoenix.PubSub.broadcast/3` are the same
subject. No shared words, perfect relevance.

## The signal we already pay for and do not spend

The editor was originally meant to find functions by their `@spec`.
That intent is half-present:

* `Llm.SourceChunks` chunks Elixir per function, spanning "its docs and
  spec through its last clause" -- so the signature **is** in
  `chunk.content`.
* `Llm.ProjectMemory.FileChunk` carries `symbols` and `module_names`,
  where `symbols` is `analysis.public_functions`: names, no types.
* `TermRetrieval` scores raw content, so a `@spec` is just more words.

Meanwhile `apps/llm/test/llm_test.exs` **enforces** a `@spec` on every
public function in every app. This repo maintains a complete, accurate,
structured type index, and nothing reads it.

That is the cheapest available win, and it is deterministic: no model,
no training pairs, no eval set, no GPU.

### Its limit, stated up front

Types answer *"what takes a `Plug.Conn.t()` and returns `{:ok, map()}`"*
exactly, and *"how do I broadcast when a player joins"* not at all. The
type index and a trained reranker are complementary signals, not
alternatives. Build the cheap one first, measure, then decide.

## The capability that makes this an editor feature

The cursor sits inside a function whose `@spec` is known. So the editor
can ask:

> what can I call here that returns what this function has to return?

That is a question term matching cannot express and a chat model cannot
answer without the index. It is what the original design was reaching
for, and nothing else in the stack can do it. Worth building toward even
if plain type search lands first.

## Where specs come from

Two sources, good at different things:

| Source | Strength | Weakness |
| --- | --- | --- |
| Source AST (`Code.string_to_quoted/2`) | Works on unsaved buffers and code that does not compile | Hand-rolled, must handle every spec shape |
| `Code.Typespec.fetch_specs/1` on BEAM | Canonical, already normalised, nothing to get wrong | Needs a compiled `_build`, so always stale for the file being edited |

An editor lives in unsaved buffers, so source-AST is the primary path.
BEAM is worth adding as enrichment for everything in `_build` that has
not changed -- which is most of a workspace, most of the time.

## Step 0: build the eval first

Do not write retrieval code before this exists. An evening's work, and
it decides what to build.

1. Hold out 200 `(question, correct_chunk)` pairs.
2. Bucket them: **type-shaped** (naming types, signatures, return
   shapes) and **intent-shaped** (describing behaviour in prose).
3. Measure `TermRetrieval`'s recall@8 per bucket.
4. Write both numbers down.

A weak type bucket means the spec index, days of deterministic work. A
weak intent bucket means the model in the appendix. A strong result in
both means retrieval is not the bottleneck and the open-buffer question
below is the better thing to chase.

For the pairs: docstrings are the free source (strip the `@doc` out of
the chunk when it is the query, or the model just relearns term
matching), `git log -p` gives intent-then-code, and the llama.cpp
backend can generate synthetic questions per chunk in volume overnight.

## Build order

Follows `AGENTS.md` layering: data shapes, pure functions, tests,
boundary, lifecycle.

1. **`Llm.Specs`** -- pure. Source text in, `[%{name, arity, args,
   return, line}]` out. Tests over real files from editor_umbrella and
   SpaceNova. Self-contained; nothing depends on it yet. **This is the
   first commit.**
2. **Shapes** -- `Llm.SourceAnalysis` calls it; `FileChunk` and
   `FileSummary` gain a `specs` field. (`metadata` would work as a
   shortcut, but first-class means a field.)
3. **`Llm.SpecIndex`** -- pure. Chunks in, a type index out; query by
   argument and return position. Tests.
4. **Boundary** -- `ContextPack.Builder` merges spec-index candidates
   with `TermRetrieval` rather than replacing it. Re-run the eval.
5. **Cursor context** -- the enclosing function's spec supplies the
   wanted return type, giving the question above.

## Open question, unrelated to ranking

During testing on 2026-12-20 the model answered about `mix.exs` from
documentation summaries while `mix.exs` was the open file, and said the
version "is not provided in the retrieved snippets". Either the budget
squeezed the buffer out, or the current file never reached the pack.
`Llm.build_context/4` from IEx shows what the pack actually contained.
Worth settling before blaming ranking for anything.

## Appendix: the trained reranker

If the intent bucket is weak, this is the answer. Two-stage retrieval:

```text
~3,000 chunks -> TermRetrieval -> ~50 candidates -> reranker -> ~8 snippets
                 cheap, wide                        slow, accurate
```

A **cross-encoder** is the shape: question and one chunk go in together,
one relevance score comes out. It sees the interaction, which is what
term matching cannot. One forward pass per candidate, hence the
shortlist. (A bi-encoder is cheaper and cacheable per chunk alongside
`FileChunk.sha256`, but never sees the pair together.)

Hard negatives matter more than positives: for a question whose true
chunk is X, take the chunks `TermRetrieval` ranks 1-20 that are not X.
Those are exactly the confusions the reranker exists to fix, and they
come free from code that already exists. Split by file, never by pair.

Bumblebee's documented fine-tuning path -- a BERT-family encoder with a
sequence-classification head through `Axon.Loop.trainer/3` -- is exactly
a cross-encoder. Start from `cross-encoder/ms-marco-MiniLM-L-6-v2` or
similar and confirm it loads through `Bumblebee.load_model/2` before
building a pipeline around it. ~20M parameters with AdamW is about
240 MB of optimizer state: comfortable on the 6 GB card. Serve with
`Nx.Serving`; inputs are ~512 tokens, so none of the sequence-length
pressure that sank `axon_model` applies.

## Appendix: what `axon_model` established

That branch replaced llama-server with Bumblebee on EXLA. It works and
is tested, and it is not practical on a 6 GB card -- Bumblebee has no
quantization, so bf16 costs 2 bytes per parameter against Q5_K_M's ~0.7,
and the editor's 13 tool schemas need a window the backend cannot
afford. Its README has the measured numbers. Kept as a record; llama.cpp
remains the generation backend.

The lesson carried here: use Bumblebee for small encoders with task
heads, which is what it is good at, and leave generation to llama.cpp.
