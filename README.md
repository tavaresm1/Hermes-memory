# Hermes-memory

Documentation and config snapshot for the Postgres + pgvector long-term
memory backend that powers Hermes Agent's `mem0` persistent memory, plus the
Ollama models it uses for local inference/embeddings and the backup pipeline
that protects it. No secrets are committed — passwords and tokens are
redacted (`__REDACTED__`) wherever a real value would otherwise appear.

## Why this exists

Hermes Agent's memory (`mem0`, OSS self-hosted mode) needs an LLM, an
embedder, and a vector store. All three live on a dedicated homelab VM
(`tav-memory`) instead of calling out to paid cloud APIs, so memory read/write
costs nothing per-call and never leaves the LAN.

## Architecture

```mermaid
flowchart LR
    subgraph hermes_host["Hermes Agent host (192.168.1.231)"]
        H[Hermes Agent]
        M0[mem0 OSS client<br/>config/mem0.json]
        GF[graphify tool<br/>read-only]
        H --> M0
        H --> GF
    end

    subgraph tav_memory["tav-memory — VM104 (192.168.1.251)"]
        direction TB
        OL["Ollama :11434<br/>llm: llama3.2:3b<br/>embedder: nomic-embed-text (768-dim)"]
        subgraph pg["PostgreSQL 18 + pgvector 0.8.7"]
            DB1[("mem0db<br/>mem0 (vector 768, HNSW)<br/>mem0_entities (vector 1536, HNSW)")]
            DB2[("tandoor<br/>Tandoor Recipes")]
        end
        BK1[/"/var/backups/postgresql<br/>pg-backup.sh — nightly 02:30, 14d retention"/]
    end

    subgraph truenas["TrueNAS 'Tav-Nas' (192.168.1.100)"]
        NFS[("NFS share<br/>Main-Share/postgres-backups")]
    end

    subgraph other["Other LAN clients"]
        PMM["PMM monitoring<br/>LXC111 .253<br/>role: pmm_monitor (read)"]
        TAND["Tandoor Recipes<br/>LXC112 .205<br/>role: tandoor"]
        NR["Node-RED<br/>192.168.1.248:1880<br/>/pg-backup-status webhook"]
    end

    GPU["Tav-Archive — bare metal<br/>i7-9700K / 32GB<br/>2x idle NVIDIA GPU<br/>(GTX 1060 6GB + GTX 1660)<br/>Option A: TrueNAS App (Docker)<br/>Option B: isolated VM passthrough<br/>see docs/gpu-acceleration.md"]
    style GPU stroke-dasharray: 5 5

    M0 -- "LLM + embeddings (HTTP)" --> OL
    OL -. "future option: move Ollama here" .-> GPU
    M0 -- "vector CRUD (libpq, scram-sha-256)" --> DB1
    GF -. "graphify_ro (read-only)" .-> DB1
    GF -. "graphify_ro (read-only)" .-> DB2
    PMM -- "metrics scrape" --> pg
    TAND -- "app db" --> DB2
    pg --> BK1
    BK1 -- "pg_backup_to_nas.sh — nightly 02:30" --> NFS
    BK1 -. "status POST" .-> NR
```

## Components

| Piece | Where | What |
|---|---|---|
| Hermes Agent | `192.168.1.231` (host `hermes`) | Runs `mem0` in OSS mode (`~/.hermes/mem0.json`); also runs the `graphify` codebase-graph tool with a read-only DB role |
| Ollama | `tav-memory` (VM104, `192.168.1.251:11434`) | `llama3.2:3b` for mem0's fact-extraction LLM, `nomic-embed-text` (768-dim) for embeddings |
| PostgreSQL 18 + pgvector | `tav-memory` | `mem0db` (this project's data) and `tandoor` (shared host, unrelated app) |
| Local backups | `tav-memory:/var/backups/postgresql` | `pg-backup.sh`, nightly 02:30, `pg_dump -Fc` per DB + `pg_dumpall --globals-only`, 14-day retention, self-verifies each dump with `pg_restore -l` |
| Offsite backups | TrueNAS `Tav-Nas` (`192.168.1.100`) via NFS at `/mnt/postgres-backups` | `pg_backup_to_nas.sh`, nightly 02:30, 14-day retention, POSTs status to a Node-RED webhook that rolls into the daily 7am health email |
| Monitoring | PMM (LXC111, `192.168.1.253`) | Scrapes via the `pmm_monitor` role |

## Database layout (`mem0db`)

```
mem0            -- primary memory table: uuid id, vector(768), jsonb payload
                   indexes: HNSW cosine on vector, GIN on lemmatized text,
                            btree on (user_id, agent_id) for pre-filtering
mem0_entities   -- mem0's optional graph/entity memory table, vector(1536)
                   (unused — see note in docs/schema.sql)
```

Full DDL: [`docs/schema.sql`](docs/schema.sql).

Roles (names only — no passwords are stored in Postgres config files; they're
in scram-sha-256 verifiers inside the DB):

| Role | Access |
|---|---|
| `mem0` | owner of `mem0db`, used by the Hermes Agent host only (`pg_hba` locks it to `192.168.1.231/32`) |
| `tandoor` | owner of `tandoor` DB |
| `graphify_ro` | read-only cross-database role for the `graphify` tool |
| `pmm_monitor` | read-only, used by Percona Monitoring & Management |
| `postgres` | superuser |

Full `pg_hba.conf`: [`config/pg_hba.conf`](config/pg_hba.conf) (IP allowlists only, no secrets — scram verifiers live in Postgres itself).

## Tuning

Postgres 18 defaults are kept almost everywhere; the only deliberate override
lives in `conf.d/10-hermes-tuning.conf` ([copy here](config/10-hermes-tuning.conf)):

- `shared_buffers` is **left at 128MB** on purpose — the whole cluster is
  ~16MB with a 100% buffer-cache hit ratio, and the host's RAM is better
  spent on Ollama's model weights. Revisit once `mem0db` passes ~1GB.
- `track_io_timing = on` — lets PMM/QAN attribute per-query I/O wait
  (measured 50.9ns/loop clock overhead via `pg_test_timing`, negligible).
- `log_min_duration_statement = 500ms` — there was no slow-query logging at
  all before this (`-1`).
- `log_autovacuum_min_duration = 0` — makes the pgvector HNSW autovacuum path
  observable in logs.
- `effective_cache_size = 10GB` — planner hint only, reserves no memory (15GB
  host).
- `hnsw.iterative_scan = relaxed_order` — pgvector ≥0.8 fix: mem0's query
  pattern (filter on `payload->>'user_id'` then `ORDER BY` vector distance)
  was post-filtering and silently returning fewer than `LIMIT` rows without
  this.

Everything else pgvector-specific (`m`, `ef_construction`, `ef_search`,
`maintenance_work_mem`) is still on stock defaults — verified against the
live indexes, researched against measured benchmarks, and confirmed fine
at the current dataset size. Full writeup, including the one real gap
worth remembering before a future `REINDEX`:
[`docs/pgvector-tuning.md`](docs/pgvector-tuning.md).

## mem0 client config

Hermes Agent's side of the connection — `~/.hermes/mem0.json` on the agent
host. Redacted example: [`config/mem0.json.example`](config/mem0.json.example).

```json
{
  "mode": "oss",
  "oss": {
    "llm":        { "provider": "ollama", "config": { "model": "llama3.2:3b", "ollama_base_url": "http://192.168.1.251:11434" } },
    "embedder":   { "provider": "ollama", "config": { "model": "nomic-embed-text", "ollama_base_url": "http://192.168.1.251:11434", "embedding_dims": 768 } },
    "vector_store": { "provider": "pgvector", "config": { "host": "192.168.1.251", "port": 5432, "user": "mem0", "dbname": "mem0db" } }
  }
}
```

## Backups

Two independent, overlapping jobs run nightly at 02:30 UTC on `tav-memory`
(cron, not systemd timers):

1. **[`pg-backup.sh`](scripts/pg-backup.sh)** — local, generic, backs up
   *every* non-template database (not just `mem0db`/`tandoor`) to
   `/var/backups/postgresql`, custom format (`-Fc`), 14-day retention.
   Verifies each dump is actually restorable with `pg_restore -l` before
   calling it a success.
2. **[`pg_backup_to_nas.sh`](scripts/pg_backup_to_nas.sh)** — offsite, targets
   `mem0db` and `tandoor` specifically, writes to the TrueNAS NFS mount at
   `/mnt/postgres-backups`, 14-day retention, and POSTs a status webhook to
   Node-RED (`http://192.168.1.248:1880/pg-backup-status`) so a failure shows
   up in the daily health-check email.

Both are driven by `/etc/cron.d/pg-backup` and `/etc/cron.d/pg_backup_to_nas`
(`30 2 * * *`).

## GPU acceleration

Not currently in use, but **Tav-Archive (the TrueNAS box) has two idle NVIDIA
GPUs** (GTX 1060 6GB + GTX 1660, both unassigned — confirmed via the TrueNAS
API) sitting ready for this. `tav-memory` and the Proxmox host have no GPU
of their own. Ollama runs CPU-only today; a GPU would speed up the
LLM/embedder legs only (pgvector's HNSW search is CPU-bound regardless, no
benefit there). Two viable paths researched: a native TrueNAS **App**
(Docker container, no isolation/reboot needed — recommended first try) or
an isolated **VM** passthrough (more setup, more isolation). Full writeup
including known pitfalls from real TrueNAS SCALE deployments:
[`docs/gpu-acceleration.md`](docs/gpu-acceleration.md).

## Status at time of writing

- PostgreSQL 18.6, pgvector 0.8.7, Ubuntu 26.04.1
- `mem0db` size: ~12MB, 453 rows in `mem0`
- Host: 8 vCPU / 14GB RAM / 48GB disk (33% used)
- PG19 was evaluated and intentionally deferred (staying on PG18 until
  19.1/19.2 matures)
