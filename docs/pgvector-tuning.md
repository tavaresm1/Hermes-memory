# pgvector tuning

## Current config, verified live (not assumed)

Checked directly against `mem0db` on `tav-memory`, not just read from docs:

```
mem0_hnsw_idx          : CREATE INDEX ... USING hnsw (vector vector_cosine_ops)
mem0_entities_hnsw_idx : CREATE INDEX ... USING hnsw (vector vector_cosine_ops)
reloptions for both    : (empty — no custom m / ef_construction at build time)
```

Both indexes were created by mem0's own bootstrap code with **zero custom
options** — meaning they're on pgvector's stock defaults:

| Parameter | Value in use | Where it's set |
|---|---|---|
| `m` (build) | 16 (default) | not overridden at `CREATE INDEX` |
| `ef_construction` (build) | 64 (default) | not overridden at `CREATE INDEX` |
| `hnsw.ef_search` (query) | 40 (default) | not overridden anywhere — confirmed via `SHOW` in a session that had touched the `vector` type (it reports "unrecognized" in a session that hasn't — pgvector's GUCs are placeholder-registered lazily) |
| `hnsw.iterative_scan` | `relaxed_order` | **is** explicitly set, in `config/10-hermes-tuning.conf` |
| `maintenance_work_mem` | 64MB (Postgres default) | not overridden anywhere |
| `work_mem` | 4MB (Postgres default) | not overridden anywhere |
| `max_parallel_maintenance_workers` | 2 (Postgres default) | not overridden anywhere |
| pgvector version | 0.8.7 | |
| PostgreSQL version | 18.6 | |

## What the research says, and what to take from it

Sources: Supabase's "Going to Production" vector guide, DigitalOcean's
pgvector best-practices doc, pgvector.app's measured HNSW benchmarks (PG
18.6 + pgvector 0.8.7 — same versions we run), and several deep-dive posts
on `maintenance_work_mem` and HNSW build time.

### `ef_search` — the knob to turn first, if ever needed

- Pure query-time setting, free to change per-session/per-role, no rebuild.
- Benchmarked (100K × 1536-dim OpenAI embeddings): default 40 gives 94.7%
  recall@10 at 2.9ms p50. Doubling it to 100 only buys +3.5 points of recall
  for ~2x latency; diminishing returns past that.
- **Not a live concern for us.** `mem0` has 453 rows. At that scale an HNSW
  index is barely distinguishable from exact search — `ef_search=40` is
  already far more thorough than the data needs. Nothing to tune here yet.

### `m` / `ef_construction` — fixed at build time, would need a `REINDEX` to change

- `m=16` is the right default for most workloads per every source;
  DigitalOcean/Supabase both explicitly recommend leaving it unless
  dataset size or accuracy requirements are unusual. Our 768-dim vectors
  (nomic-embed-text) are smaller than the 1536-dim benchmarks cited, so if
  anything our build times and index sizes will be *better* than those
  numbers at the same row count.
- `ef_construction=64` (default) is the right call for fast builds;
  bumping to 128 only matters once you need ≥99% recall at scale, which is
  nowhere close to relevant at 453 rows.
- **No action needed now.**

### `maintenance_work_mem` — the one that actually matters, but only at scale

This is the one real gap worth flagging. Every source agrees: pgvector
builds the HNSW graph **in memory**, bounded by `maintenance_work_mem`
(Postgres default: 64MB). Once the graph outgrows that budget, Postgres
prints:
```
NOTICE:  hnsw graph no longer fits into maintenance_work_mem after N tuples
DETAIL:  Building will take significantly more time.
```
...and falls back to a disk-based build that's measured at **5-10x slower**
in multiple independent benchmarks (9 min → 1.5 min; 15 min → 5 min, etc.,
depending on dimensions and row count).

At today's size (453 rows, ~12MB db, index itself a few MB) this has never
triggered and won't for a long while — the whole graph fits in the default
64MB many times over. But it's the single biggest lever for the day a
`REINDEX` is needed on a materially larger table, and it costs nothing to
know in advance:

```sql
-- Set for the build session only, not globally — leave headroom on a 15GB host
SET maintenance_work_mem = '1GB';
CREATE INDEX CONCURRENTLY ... USING hnsw (...);
RESET maintenance_work_mem;
```

`CONCURRENTLY` matters too — it avoids blocking writes during a rebuild,
relevant if mem0 is actively writing memories while a reindex runs.

### The Docker `/dev/shm` pitfall — doesn't apply to us

Several of the best sources flag that **parallel** HNSW builds share memory
through `/dev/shm`, and Docker containers default to a tiny 64MB there,
causing parallel builds to crash with obscure OOM errors unless
`shm_size` is raised to match `maintenance_work_mem`. This is a real,
commonly-hit problem — but `tav-memory`'s Postgres is a **native apt
install directly on Ubuntu**, not containerized, so there's no `/dev/shm`
ceiling to worry about. Worth knowing specifically because mem0's own
official self-hosted Docker Compose stack (`pgvector/pgvector:pg17`) *would*
hit this if someone scaled it up without setting `shm_size` — our bare-metal
setup is structurally immune to that specific failure mode.

### How mem0's own reference stack compares

mem0's official `server/docker-compose.yaml` ships `pgvector/pgvector:pg17`
(PostgreSQL 17, pgvector 0.8.0) in a container, defaulting to OpenAI for
both LLM and embeddings. Our setup is ahead of that reference on every
axis that matters here: PostgreSQL 18.6 vs 17, pgvector 0.8.7 vs 0.8.0,
native install (no container memory ceilings) vs Docker, and fully local
Ollama models vs a per-call OpenAI bill.

### Hybrid search — already following best practice, for free

pgvector's own docs recommend combining the vector index with Postgres
full-text search for hybrid retrieval. mem0's schema already does exactly
that: the `mem0_text_lemmatized_idx` GIN index on
`to_tsvector(payload->>'text_lemmatized')` sits alongside the HNSW index on
every table. No action needed — this was mem0's design, not something we
added, but it's worth knowing it already matches the recommended pattern.

## mem0-specific findings (researched against mem0's own GitHub issues, verified against our installed code)

Generic pgvector advice is one thing; mem0's *own* pgvector integration has
had real, documented bugs independent of how Postgres itself is tuned.
Checked the actual installed file
(`mem0/vector_stores/pgvector.py` in the Hermes venv) against each one
rather than trusting the issue tracker alone.

### Score-inversion bug (mem0 #6883) — confirmed fixed in our version

Versions through mem0ai 2.0.4 had a real correctness bug: the pgvector
backend returns cosine *distance* (lower = closer) but mem0's
`score_and_rank` assumed a *similarity* score (higher = closer) and sorted
descending — silently ranking the **farthest** candidates first and
dropping exact matches past the similarity threshold gate. Measured impact
in the report: 46 of 50 "top" results weren't actually among the 50
nearest vectors.

Fixed upstream 2026-06-05 (commit `7ac8ab1`), converting at the store
boundary: `score=max(0.0, 1.0 - float(distance))`. **Checked our installed
file directly — we're on mem0ai 2.2.1, well past the fix, and line 367
reads exactly `score=max(0.0, 1.0 - float(r[1])), ...` — the fix is
present.** Not a theoretical "should be fine," confirmed in our own code.

### HNSW + `user_id` filter post-filtering bug (mem0 #7598) — doesn't affect us, and we were already ahead of the proposed fix

Open issue: mem0's pgvector `search()` filters by
`payload->>'user_id' = ...` *after* an HNSW scan that only returns
`hnsw.ef_search` (default 40) rows total — across *all* users sharing the
table. In a genuinely multi-tenant deployment (many distinct `user_id`
values in one collection), a user who owns a small share of the rows can
get back almost nothing once the table is big enough for Postgres to
prefer the HNSW index over a sequential scan. Measured: 200 users × 1,000
rows → mean 0.3 rows returned per query, 0.6% recall.

Two things worth knowing about this for us specifically:

1. **It doesn't apply to our deployment as configured.** `mem0.json` has a
   single static `user_id` ("tavaresm1") and `agent_id` ("hermes") — every
   row in `mem0db.mem0` already matches that filter, so there's no
   "small share of a shared table" scenario to post-filter away.
2. **We already have one of the three proposed fixes, predating the
   upstream proposal.** The issue's first recommended fix is a btree
   expression index on `payload->>'user_id'`/`'agent_id'` so the planner
   can narrow before ranking. Checked mem0's actual `create_col()` method
   in our installed version — **it does not create this index itself**,
   only the HNSW and GIN-lemmatized indexes. Our `mem0_user_agent_idx`
   (see `docs/schema.sql`) was added manually in an earlier tuning pass,
   ahead of mem0 proposing it upstream. Harmless even though our
   single-user setup doesn't need it for the post-filtering bug, and it
   costs nothing to keep.

The issue's second proposed fix — set `hnsw.ef_search`/`hnsw.iterative_scan`
per-query inside `search()` — is **not** in our installed version either
(confirmed: no occurrence of either string in `pgvector.py`). This is why
setting `hnsw.iterative_scan = relaxed_order` as a *server-wide* GUC in
`10-hermes-tuning.conf` mattered: mem0 never sets it itself, so without the
global default every one of mem0's queries would silently cap at 40
candidates with no override path. The comment already in that config file
says exactly this.

### Known ceiling at extreme scale (mem0's own engineering blog) — not relevant to us, but worth knowing

mem0's own team published a writeup ("How We Cut Vector Search Latency by
70x") describing hitting a wall at **1.15TB** / high-selectivity filters:
the Postgres planner stopped using their HNSW indexes entirely (0 scans
logged) in favor of an 8-14 second sequential scan, and the unused indexes
were quietly costing 325GB of storage. Their fix was dropping pgvector
entirely for Turbopuffer (object-storage-backed vector search). Their own
guidance: "if you have under roughly 10 million vectors and simple
queries, you probably should not migrate." We have 453 rows. This is
purely a documented ceiling for context, not a concern at any scale this
deployment will realistically reach.

### Community experience (r/hermesagent, r/AI_Agents) — qualitative, not a recommendation

Worth knowing as context: self-hosting mem0 is reported to work correctly
but to shift real engineering effort onto you — extraction-prompt tuning
(what counts as memory-worthy), dedup logic (near-duplicate entries
accumulating), and retrieval-relevance monitoring are all "bring your own"
according to multiple self-hosters, including a Hermes user specifically
(r/hermesagent) who eventually switched to an alternative framework
(EverOS) to get those pieces pre-built. Not acting on this — our current
setup works and this write-up is about the Postgres/pgvector layer, not a
case for switching memory frameworks — but worth having on record as
real-world signal about where the maintenance burden in a mem0 setup
actually lives (it's not the database tuning).

## Recommendation

Nothing to change today. The two things worth remembering for later:

1. **Before any `REINDEX` on `mem0` or `mem0_entities` once the table has
   grown materially** (tens of thousands of rows, not hundreds): `SET
   maintenance_work_mem` to roughly the size of the finished index for that
   one session, and use `CREATE INDEX CONCURRENTLY` / `REINDEX ... 
   CONCURRENTLY` so writes aren't blocked. This is a session-level `SET`,
   not a server restart.
2. **Scale checkpoint, tied to the existing `shared_buffers` note in the
   README**: once `mem0db` passes roughly 1GB (same threshold already
   flagged for revisiting `shared_buffers`), it's worth re-benchmarking
   `ef_search` against real queries rather than assuming the default 40
   still gives acceptable recall — that's also the point where `m` /
   `ef_construction` tuning would start to matter and require an actual
   `REINDEX` to apply.

Until then: the stock pgvector defaults mem0 shipped with are the correct
choice for this dataset size, and the host's one real gap
(`maintenance_work_mem`) is a zero-cost, session-scoped fix to apply only
when it's actually needed.

One mem0-version-specific action: when the Hermes Agent venv next upgrades
`mem0ai`, diff `vector_stores/pgvector.py` against what's documented here
(score conversion at line ~367, no per-query `ef_search`/`iterative_scan`,
no auto-created `user_id` index) — any of those could change and would be
worth re-checking against this doc rather than assuming nothing moved.
