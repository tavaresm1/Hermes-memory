# GPU acceleration (not yet implemented — options for later)

## Current state

Neither `tav-memory` (VM104) nor the Proxmox host it runs on (`pve`, a Dell
PowerEdge R610) has a discrete GPU. Checked directly:

- `tav-memory`: `lspci` shows only the QEMU virtual VGA device (`1234:1111`)
  — no GPU passed through, no `nvidia-smi`.
- `pve` host: `lspci` shows a Matrox G200eW (`102b:0532`) — that's the
  iDRAC/BMC's on-board remote-console VGA chip, not a usable GPU. There is no
  discrete graphics card in this server at all today.

So right now, Ollama (`llama3.2:3b` for mem0's fact-extraction LLM,
`nomic-embed-text` for embeddings) runs **CPU-only** on `tav-memory`'s 8
vCPUs. That's fine at the current volume (453 rows, ~12MB db) but will get
slower as memory grows and as bigger LLMs get considered.

## What a GPU would and wouldn't help

| Component | GPU helps? | Why |
|---|---|---|
| Ollama LLM (fact extraction) | Yes | Transformer inference is the classic GPU win — llama3.2:3b would go from CPU tokens/sec to GPU tokens/sec, a large multiple |
| Ollama embedder (nomic-embed-text) | Yes | Same — embedding generation is also a forward pass through a transformer |
| PostgreSQL / pgvector HNSW search | **No** | Standard pgvector's HNSW index build and ANN search are CPU-only; there's no CUDA index type in use here. A GPU would do nothing for query latency on the `mem0db` side |

So any GPU investment should target **Ollama specifically**, not Postgres.

## Options, cheapest/simplest first

### 1. Point Ollama at a GPU machine you already own (zero hardware spend)

If any LAN machine already has an NVIDIA GPU (a gaming PC, etc.), the
lowest-effort win is to run Ollama there instead of on `tav-memory`, and
just change two URLs in `~/.hermes/mem0.json`:

```json
"ollama_base_url": "http://<gpu-machine-ip>:11434"
```

(both under `llm.config` and `embedder.config`). Install Ollama natively on
that machine (`curl -fsSL https://ollama.com/install.sh | sh` detects the
GPU automatically), pull the same two models (`llama3.2:3b`,
`nomic-embed-text`), open port 11434 to the LAN, done. Postgres/pgvector
stays exactly where it is on `tav-memory` — this only moves the inference
leg of the diagram.

Tradeoff: that machine has to be on and reachable whenever Hermes writes or
recalls a memory. Fine for a homelab where the box is usually on; not fine
if it's a laptop that sleeps.

### 2. PCIe GPU passthrough to `tav-memory` on Proxmox

Keeps everything on one box, but requires buying a GPU and has real
constraints here:

- The `pve` host is a **2009-era Dell PowerEdge R610** — PCIe 2.0 slots only,
  and a 1U chassis with limited slot count/airflow/length clearance. Most
  modern consumer GPUs (even entry-level ones) are physically oversized and
  power-hungry for this chassis; a low-profile / single-slot card (e.g. an
  older Quadro, or a passively-cooled low-power card) is the realistic fit,
  not a current-gen gaming card.
- Needs IOMMU/VT-d enabled in BIOS and `vfio-pci` passthrough configured on
  `pve` (standard Proxmox PCI passthrough procedure — assign the GPU's IOMMU
  group to the VM in `/etc/pve/qemu-server/104.conf`, blacklist the host
  driver for that device).
- Once passed through, install the NVIDIA driver + CUDA toolkit inside
  `tav-memory` and Ollama will auto-detect and use the GPU — no config
  change needed on the mem0/Hermes side.

Given the R610's age, this is the least attractive option on *this specific
host* — it's more of a "if replacing the Proxmox host anyway" plan.

### 3. Small dedicated inference box

A cheap mini-PC or SBC with a modern low-power GPU (or an eGPU over
Thunderbolt/OCuLink) running just Ollama, same idea as option 1 but
purpose-built and always-on. Same two-URL change in `mem0.json`. This is the
option that best matches "always-on homelab appliance" without fighting the
R610's physical constraints.

## Recommendation

At current memory volume (453 rows), CPU inference is not a bottleneck —
this is a "do it when it starts to hurt" upgrade, not urgent. If/when it's
worth doing: option 1 (point at an existing GPU machine) is the fastest test
of whether GPU inference is worth the investment at all, with zero
hardware spend and a two-line config change to revert. Option 3 is the right
long-term fix if that test pays off. Option 2 (passthrough on the R610) is
the path of most resistance given the host's age — only worth it if the
Proxmox host itself gets replaced with newer hardware.
