# GPU acceleration

## Update: Tav-Archive has two idle GPUs — this is no longer hypothetical

Checked via the TrueNAS API (`device.get_gpus` on Tav-Archive, 192.168.1.210):

| GPU | PCI slot | Status |
|---|---|---|
| NVIDIA GeForce GTX 1060 6GB | `0000:01:00.0` | `available_to_host: true` — not assigned to any VM/app |
| NVIDIA GeForce GTX 1660 | `0000:02:00.0` | `available_to_host: true` — not assigned to any VM/app |

Tav-Archive itself: bare-metal TrueNAS SCALE 27.0.0-RC.1, Intel i7-9700K (8
cores), 32GB RAM. Both GPUs are free for passthrough right now — no purchase
needed, no existing workload to disrupt.

This makes **moving Ollama to (or near) Tav-Archive** the clear winner over
every option below, all of which assumed no GPU existed anywhere in the
homelab (see "Original assessment" below for context on `tav-memory`/`pve`,
which still have no GPU).

### Recommended path

1. On Tav-Archive, create a VM (TrueNAS SCALE supports this natively) and
   passthrough **one** of the two GPUs to it — leave the other free for
   something else later (e.g. transcoding, a second model, or a future
   project). The GTX 1660 is the newer/faster card if only one is needed.
2. Install the NVIDIA driver + Ollama inside that VM, pull the same two
   models (`llama3.2:3b`, `nomic-embed-text`) that `tav-memory` currently
   runs on CPU.
3. Point `~/.hermes/mem0.json` at the new VM's IP for both `llm.config` and
   `embedder.config`'s `ollama_base_url` — two lines, no other changes.
4. Leave `tav-memory`'s Postgres/pgvector exactly where it is — GPU doesn't
   help pgvector's HNSW search (see table below), only the Ollama legs.
5. Decommission Ollama on `tav-memory` once the new one is verified working,
   freeing those CPU cycles back to Postgres/the VM's other duties.

This is strictly better than Option 1 from the original assessment (point at
"some LAN machine that happens to have a GPU") because Tav-Archive is a
NAS — always on, always reachable, not a desktop that sleeps or reboots for
updates.

## What a GPU would and wouldn't help

| Component | GPU helps? | Why |
|---|---|---|
| Ollama LLM (fact extraction) | Yes | Transformer inference is the classic GPU win — llama3.2:3b would go from CPU tokens/sec to GPU tokens/sec, a large multiple |
| Ollama embedder (nomic-embed-text) | Yes | Same — embedding generation is also a forward pass through a transformer |
| PostgreSQL / pgvector HNSW search | **No** | Standard pgvector's HNSW index build and ANN search are CPU-only; there's no CUDA index type in use here. A GPU would do nothing for query latency on the `mem0db` side |

So any GPU investment should target **Ollama specifically**, not Postgres.

## Original assessment (kept for context — written before the Tav-Archive GPUs were found)

Neither `tav-memory` (VM104) nor the Proxmox host it runs on (`pve`, a Dell
PowerEdge R610) has a discrete GPU. Checked directly:

- `tav-memory`: `lspci` shows only the QEMU virtual VGA device (`1234:1111`)
  — no GPU passed through, no `nvidia-smi`.
- `pve` host: `lspci` shows a Matrox G200eW (`102b:0532`) — that's the
  iDRAC/BMC's on-board remote-console VGA chip, not a usable GPU. There is no
  discrete graphics card in this server at all.

So Ollama runs **CPU-only** on `tav-memory` today. That's fine at the
current volume (453 rows, ~12MB db) but will get slower as memory grows.

### Other options considered, now superseded by the Tav-Archive discovery

- **Point at an existing GPU machine** — this is exactly what Tav-Archive
  now is; see "Recommended path" above.
- **PCIe passthrough on the R610 (`pve`)** — still unattractive: 2009-era
  1U chassis, PCIe 2.0, poor physical/thermal fit for a modern card. Not
  needed now that Tav-Archive already has two GPUs sitting idle.
- **Dedicated inference box** — also superseded; Tav-Archive already is
  one, with hardware already paid for and already on 24/7.

## Recommendation

Do the Tav-Archive passthrough (see "Recommended path" above) whenever
Ollama's CPU inference time actually becomes a bottleneck — at today's
volume (453 rows) it isn't one yet, but the hardware is sitting there ready
whenever it's worth the ~30 minutes of setup.
