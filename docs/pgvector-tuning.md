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
