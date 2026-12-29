# Symbrella Core

This dependency-free Mix package extracts the pure working-memory functions
from bushman77/Symbrella's apps/brain/lib/brain/working_memory.ex and the
scoring functions from apps/brain/lib/brain/hippocampus/scoring.ex. The
editor uses a local path dependency. The original Symbrella project remains
independent. Changes to the extracted code do not sync automatically.

## Editor integration

Set VENICE_SYMBRELLA=1 for a Venice read-only text investigation.
Unset it or set it to 0 for the V3 baseline. VENICE_INVESTIGATION=0 disables
both investigation modes. No extra inference provider is required.

Working memory keeps at most 96 current source lines and presents up to 20.
Items have a half-life of five rounds. A fresh CLI run ranks stored locations
by query/path term overlap and recency, then requests up to 12 individual
lines through the existing workspace router. The cache is a hint. A recalled
line must match its trimmed SHA-256 fingerprint. Changed, moved or inaccessible
lines are skipped. Matching one line cannot establish that its function still
behaves the same way. Reread surrounding code before relying on it.

The local index holds relative paths, line numbers, timestamps and fingerprints.
No raw source or answers are persisted by this index. Revalidated lines may be
included in Venice prompts. The existing editor history is separate.
The cache is scoped by expanded workspace root and Git branch name. Detached
HEADs share a namespace. Locations expire from recall after 30 days.
On Linux the index lives under
`$XDG_CACHE_HOME/editor_umbrella/symbrella-v1` (normally
`~/.cache/editor_umbrella/symbrella-v1`). Removing that directory clears
the indexes. Concurrent CLI writes use atomic replacement, with last writer
winning when updates overlap.

## Measuring results

Run mix test from the umbrella root. Compare the same read-only assignment
with the same workspace, model and settings in three conditions.

1. V3 with VENICE_SYMBRELLA=0.
2. V4 with VENICE_SYMBRELLA=1 and an empty index.
3. V4 again with VENICE_SYMBRELLA=1 and that index intact.

Each live run can incur API costs. Record elapsed time, USD, prompt tokens,
repeated reads, recall hits, stop reason and actual findings. Check citations
against source. Coverage only verifies observed line ranges. It does not prove
the model's interpretation. Repeated reads still go through the router so
modified code is visible. The first run may cost more.
