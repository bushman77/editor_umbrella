# Plan: a trained reranker for context-pack retrieval

Status: not started. This is a design note, written after the
`axon_model` experiment, so the next person to pick it up (probably
future us) does not have to re-derive it.

## The problem this solves

`Llm.ContextPack.Builder` has a budget and more candidate snippets than
fit in it. Which ones make the cut is decided by
`Llm.ContextPack.TermRetrieval`, which ranks by overlap between the
question's terms and a chunk's text, module names and symbols.

Term overlap cannot know that *"how do I broadcast when a player joins"*
and a `handle_join/3` that calls `Phoenix.PubSub.broadcast/3` are about
the same thing. No shared words, perfect relevance. That gap is what a
reranker closes.

## Two-stage retrieval

```text
~3,000 chunks  ->  TermRetrieval  ->  ~50 candidates  ->  reranker  ->  ~8 snippets
                   cheap, wide                            slow, accurate
```

`TermRetrieval` is not replaced. It becomes the candidate generator and
is tuned for recall rather than precision; the reranker supplies the
precision on a shortlist small enough to afford an accurate model.

A **cross-encoder** is the right shape: the question and one chunk go in
together and a single relevance score comes out. It sees the interaction
between the two, which is what term matching cannot do. The cost is one
forward pass per candidate, which is why it only ever runs on ~50.

(A bi-encoder -- embed question and chunk separately, rank by cosine --
is cheaper and cacheable per chunk alongside the `sha256` already on
`FileChunk`, but it never sees the pair together and is correspondingly
weaker. Worth revisiting if cross-encoder latency bites.)

## Do the cheap structured signal first

The editor was originally designed to find functions by their `@spec`,
and that intent has been half-lost. `Llm.SourceChunks` still captures it
-- each chunk spans "its docs and spec through its last clause", so the
signature is in `chunk.content` -- but nothing uses it structurally.
`TermRetrieval.score/2` matches question terms against the whole chunk
body, so a `@spec` is just more words. `FileChunk.symbols` holds
`analysis.public_functions`: names, no types.

This repo is unusual in that `llm_test.exs` **enforces** a `@spec` on
every public function. That is a complete, maintained, structured type
index already being paid for and not being spent.

A spec-aware scorer needs no model, no training pairs, no eval set and
no GPU: parse the specs, index by argument and return type, and match
against the types implied by the question or by the code around the
cursor. Days of work, not weekends.

Its limit is real, though. Types answer *"what takes a `Plug.Conn.t()`
and returns `{:ok, map()}`"* exactly and *"how do I broadcast when a
player joins"* not at all. The two signals are complementary, not
alternatives -- which is why the eval below should bucket its questions
by kind.

## Step 0: build the eval first

Do not write model code before this exists. It is an evening's work and
it may make the rest unnecessary.

1. Hold out 200 `(question, correct_chunk)` pairs (see below).
2. Bucket them: **type-shaped** questions (naming types, signatures or
   return shapes) and **intent-shaped** ones (describing behaviour in
   prose). A spec index wins the first bucket; only a trained model
   touches the second.
3. Measure `TermRetrieval`'s recall@8 per bucket: how often is the
   correct chunk in the top 8?
4. Write both numbers down.

If the baseline is already ~0.9 there is little to win here, and the
time is better spent on why the current file's buffer does not always
reach the pack. If it is ~0.4 there is a real problem. The split decides
*which* problem: a weak type bucket is a spec index, days of
deterministic work; a weak intent bucket is the model below. Either way,
every later claim gets measured against these numbers instead of against
a feeling.

## Where the training pairs come from

`Llm.ProjectMemory.FileChunk` gives us `path`, `content`, `summary`,
`symbols`, `module_names`, `start_line`, `end_line`, `sha256`. What it
does not give us is questions. Three ways to manufacture them:

### 1. Docstrings (free, limited volume)

Elixir puts `@doc` immediately above `def` and chunking is per function,
so the docstring is a natural-language query for the code beneath it.

**Strip the `@doc` out of `content` when it is used as the query.** If
it stays, the model learns "find the chunk containing these exact
words", which is `TermRetrieval` with extra steps and a slower runtime.

Expect low thousands of pairs across editor_umbrella and SpaceNova,
biased toward documented code.

### 2. Commit messages (medium volume, closest shape)

`git log -p` yields intent followed by the code that satisfied it, which
is nearer to the real task than a docstring is. Filter to messages over
~30 characters touching 3 files or fewer; "wip" and "fix typo" are
noise that will teach the model nothing.

### 3. Synthetic questions (high volume, best distribution)

Point the llama.cpp backend's Qwen3-4B at each chunk:

> Write a question a developer working in this codebase would ask that
> this code answers.

This produces exactly the query distribution the editor serves, in
whatever volume is wanted, overnight, on hardware already present.
Expect 20k+ pairs. This is the main source; 1 and 2 are the sanity
check that the synthetic questions are not drifting.

## Hard negatives matter more than positives

Random negatives are trivially separable and teach almost nothing. Mine
them from the first stage instead: for a question whose true chunk is X,
take the chunks `TermRetrieval` ranks 1-20 that are **not** X. Those are
precisely the confusions the reranker exists to resolve, and they come
free from code that already exists.

## Split by file, never by pair

Two chunks from one module on opposite sides of the split leak structure
and produce a flattering number that will not survive a real question.
Hold out whole files, preferably whole apps.

## Model and stack

Bumblebee's one documented fine-tuning path -- a BERT-family encoder
with a sequence-classification head trained through
`Axon.Loop.trainer/3` -- is exactly a cross-encoder's shape. Note that
this is Bumblebee used for what it is good at; the `axon_model` branch
failed because it asked Bumblebee to serve a chat LLM on 6 GB, which is
a different question entirely.

Start from `cross-encoder/ms-marco-MiniLM-L-6-v2` or similar, and
**confirm it loads through `Bumblebee.load_model/2` before building a
pipeline around it.** A ~20M parameter model with AdamW is roughly
240 MB of optimizer state: comfortable on the 6 GB card, unlike anything
generative.

Serve it with `Nx.Serving`, in-process. Inputs are small (a question
plus one chunk, ~512 tokens), so none of the sequence-length pressure
that sank the other branch applies here.

## Where it plugs in

Between `TermRetrieval` and the snippet allocation in
`Llm.ContextPack.Builder`. `Llm.Budget` is untouched: the reranker
changes *which* snippets fill the 30% share, not how large that share
is. llama.cpp keeps doing the generation.

## What this does not fix

Snippet ranking only. It does not address the open editor buffer failing
to reach the pack, which is a separate bug and should be diagnosed on
its own -- `Llm.build_context/4` from IEx shows what the pack actually
contained.

## Effort

| Step | Rough cost |
| --- | --- |
| Eval harness and baseline number | an evening |
| Pair generation and hard negatives | a weekend |
| Training and measurement | a weekend |
| Integration into the builder | a day |

Provided step 0 says it is worth doing.
