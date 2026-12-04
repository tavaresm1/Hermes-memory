# GPU acceleration

## Tav-Archive has two idle GPUs — confirmed, not hypothetical

Checked via the TrueNAS API (`device.get_gpus` on Tav-Archive, 192.168.1.210):

| GPU | PCI slot | Status |
|---|---|---|
| NVIDIA GeForce GTX 1060 6GB | `0000:01:00.0` | `available_to_host: true` — not assigned to any VM/app |
| NVIDIA GeForce GTX 1660 | `0000:02:00.0` | `available_to_host: true` — not assigned to any VM/app |

Tav-Archive itself: bare-metal TrueNAS SCALE **27.0.0-RC.1** (a release
candidate — see caveats below), Intel i7-9700K (8 cores), 32GB RAM. Both
GPUs are free right now — no purchase needed, no existing workload to
disrupt. Neither `tav-memory` (where Postgres/pgvector live) nor the
Proxmox host underneath it has a GPU of its own (verified via `lspci`:
`tav-memory` shows only the QEMU virtual VGA device, the Proxmox host
`pve` — a Dell R610 — shows only its iDRAC/BMC console chip).

## Two ways to give Ollama a GPU on Tav-Archive

With two GPUs available, these aren't mutually exclusive — one GPU could
run Ollama as an App while the other stays free (or gets isolated for a VM
later for something else entirely).

### Option A — TrueNAS App (Docker container), recommended first try

TrueNAS SCALE 27.x's Apps system runs on Docker and can hand a GPU to a
container directly — **no GPU isolation, no reboot, no VM**:

1. Apps → Settings → tick "Install NVIDIA Drivers" (TrueNAS manages the
   driver itself; you cannot `apt install` it manually — SCALE blocks that).
2. Install the official **Ollama** Community App (or a custom
   docker-compose-style app if you want more control over env vars/volumes).
3. Edit the app, pick the GPU in its GPU selector, redeploy. If the GUI
   picker doesn't show the card (a recurring forum complaint), fall back to
   the API directly:
   ```
   nvidia-smi --query-gpu=pci.bus_id,gpu_uuid --format=csv   # get the real IDs first
   midclt call -job app.update ollama '{"values": {"resources": {"gpus": {
     "use_all_gpus": false,
     "nvidia_gpu_selection": {"0000:02:00.0": {"use_gpu": true, "uuid": "GPU-xxxxxxxx-..."}}
   }}}}'
   ```
4. Pull the same two models `tav-memory` currently runs on CPU:
   `llama3.2:3b` and `nomic-embed-text`. Both are tiny for a 6GB card —
   llama3.2:3b needs ~3GB VRAM, nomic-embed-text barely registers — so
   either the 1060 or the 1660 has comfortable headroom.
5. Point `~/.hermes/mem0.json`'s `llm.config.ollama_base_url` and
   `embedder.config.ollama_base_url` at Tav-Archive's IP:11434. Two lines,
   no other changes. `tav-memory`'s Postgres/pgvector stays exactly where
   it is — a GPU does nothing for pgvector's HNSW search (see table below),
   only for the Ollama legs.
6. Once verified working, stop Ollama on `tav-memory` to free those CPU
   cycles back to Postgres.

This is fully reversible — uncheck "use_gpu" and redeploy to give the card
back, no reboot needed.

### Option B — Isolated GPU passthrough to a VM

More ceremony, more isolation. Needed only if you want Ollama fully
separated from TrueNAS's own Docker runtime, or on a different OS:

1. System → Advanced → Isolated GPU Device(s) → select one GPU to isolate
   for VM-only use. **Requires a reboot** to take effect. The other GPU
   stays available to the host/Apps.
2. Create the VM, allocate the isolated GPU to it during VM setup.
3. Inside the VM: install the NVIDIA driver + Ollama normally, same model
   pulls, same `mem0.json` change as Option A.

A VM is strictly more isolated but strictly more setup than an App — try A
first.

## Known pitfalls (from real TrueNAS SCALE deployments, worth knowing before starting)

- **GPU UUID goes stale after a TrueNAS upgrade.** An app that was working
  can fail to start because it's still referencing an old GPU-UUID. Fix:
  re-run `nvidia-smi --query-gpu=pci.bus_id,gpu_uuid --format=csv` to get
  the current UUID and re-run the `midclt app.update` call above.
- **GPU "disappearing" after an app stops/restarts.** A few forum reports
  describe the NVIDIA driver crashing or getting stuck on container
  shutdown; `dmesg | grep -i nvrm` right after is the first diagnostic step
  if Ollama suddenly can't see the card.
- **27.0.0-RC.1 is a release candidate.** NVIDIA driver bundling inside
  TrueNAS SCALE has broken across minor version bumps before (24.10.1 and
  25.04.1 both had known GPU-app regressions, fixed in the next point
  release) — being on an RC means hitting any fresh bug before it's been
  reported/fixed elsewhere. Worth checking the TrueNAS forums for Goldeye
  GPU threads before relying on this for anything time-sensitive, and worth
  testing Option A on a throwaway app first rather than wiring it straight
  into production `mem0.json`.
- **Pin the CUDA/driver version expectation** if going the custom-app
  compose route — a silent fallback to CPU after a driver bump is a known
  failure mode that's easy to miss (chat still works, just slow).

## What a GPU would and wouldn't help

| Component | GPU helps? | Why |
|---|---|---|
| Ollama LLM (fact extraction) | Yes | Transformer inference is the classic GPU win — llama3.2:3b would go from CPU tokens/sec to GPU tokens/sec, a large multiple |
| Ollama embedder (nomic-embed-text) | Yes | Same — embedding generation is also a forward pass through a transformer |
| PostgreSQL / pgvector HNSW search | **No** | Standard pgvector's HNSW index build and ANN search are CPU-only; there's no CUDA index type in use here. A GPU would do nothing for query latency on the `mem0db` side |

So any GPU investment should target **Ollama specifically**, not Postgres.

## Recommendation

Try Option A (TrueNAS App) first — it's reversible in seconds and needs no
reboot. Test it standalone (curl the Ollama API directly on Tav-Archive)
before pointing `mem0.json` at it, given the RC-version caveat above. Only
reach for Option B (isolated VM passthrough) if the App route hits a wall
specific to this TrueNAS build, or if full isolation from TrueNAS's Docker
runtime becomes a requirement later.

At today's memory volume (453 rows) CPU inference on `tav-memory` isn't a
bottleneck yet — this is a "worth trying since the hardware is free and
idle" upgrade, not an urgent one.
