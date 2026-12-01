# Gemma on an Intel Arc laptop under WSL2: memory held by the model file, and slow first loads

Status: implemented and checked (2026-12-01), on the machine below, from inside WSL and from the Windows side
(vmmemWSL, GPU shared memory and free memory read through PowerShell from WSL).

## Setup

| | |
|---|---|
| Machine | Laptop, Intel Core Ultra (Lunar Lake) with the integrated Arc 140V GPU: no dedicated VRAM, the GPU uses system RAM |
| OS | Windows 11 host, Ubuntu in WSL2 (20 GB given to the VM), Docker inside WSL |
| Server | llama.cpp `server-intel` image (SYCL / Level Zero), GPU reached through WSL's `/dev/dxg` |
| Mode | llama.cpp router mode: the model is loaded on request (`POST /models/load`) and unloaded when unused (`/models/unload`); Cortex drives both |
| Model | `gemma-4-E4B-it-UD-Q4_K_XL.gguf` (5.1 GB), vision projector `mmproj-F16.gguf` (1.0 GB), MTP draft `mtp-gemma-4-E4B-it.gguf` (99 MB) |
| Settings | all layers on the GPU (`n-gpu-layers = 99`), context 16,384 tokens, 1 slot, load mode `auto` (memory-mapped) |
| Model files | on WSL's native ext4 (`/dev/sdd`), bind-mounted read-only into the container. Not on a `/mnt/c` (9P) path |

## Problem

Two symptoms:

1. **Memory looks full.** Windows shows the WSL VM near its limit, even when Gemma is not loaded.
2. **The first load after a container restart is slow.** About 170 s, against 13–15 s for the following loads.
   Cortex waits up to 10 minutes for a load and tells the person it is loading, but three minutes is too long.

## What we measured

| Observation | Value |
|---|---|
| The model file's pages in the container's page cache while Gemma is loaded | 4.8 GB |
| The same after Gemma is unloaded (the router's model process has exited) | 5.0 GB |
| The container's own memory after unloading (`anon`) | 9 MB |
| The VM's `used` memory when Gemma loads | rises only 0.3–0.7 GB |
| GPU shared memory as Windows reports it, Gemma loaded (measured earlier) | 2.3 GB → 7.6 GB |
| Reading the 5.1 GB file cold, sequentially (`dd`) | 5 s (1.0 GB/s) |
| Load with the file cached, same container | 15 s |
| Load with the file evicted from the cache, same container | 15 s |
| First load after a container restart, file cached or not | 163–174 s |

## Root causes

1. **The model file stays in the page cache beside the GPU's copy.** llama.cpp memory-maps the file, copies the
   weights to the GPU, and the file's pages stay in the WSL VM's page cache. On this GPU the "GPU copy" is itself
   system RAM; under WSL it is allocated by the Windows driver, outside the VM's own accounting (the VM's `used`
   barely moves, while Windows' GPU shared memory grows by about 5 GB). So the weights are held twice: once by the
   GPU, once as cached file pages in the VM. After unloading, the cached copy stays. Linux would reclaim it under
   pressure, but until it does, Windows counts it as memory the VM holds.
   Measured from Windows: the GPU allocation is part of `vmmemWSL` (it grew 8.4 GB on a load: 5.4 GB of GPU shared
   memory, the 2.3 GB CPU part, ~0.7 GB of the process), though not of the VM's own `used`.

2. **Intel's compiled GPU kernels are thrown away with every container.** The Level Zero runtime caches the kernels
   it compiles in `/root/.cache/neo_compiler_cache`, inside the container's own filesystem. A recreated or restarted
   container starts with no cache and recompiles them during the first load. That load takes about 170 s; once the
   cache exists, the next load takes 15 s. The file cache plays no part: evicted or not, the load time is the same.

## What we tried that did not work

| Attempt | Result |
|---|---|
| `--load-mode dio` (direct I/O, to bypass the page cache) | Every read failed with `EFAULT` ("Bad address") and fell back to buffered I/O: 163 s a load, and the file was still cached (4.1 GB). Direct I/O cannot read into the GPU-backed buffers under WSL |
| `--load-mode none` (plain reads instead of mmap) | The file is still cached (5.0 GB): buffered reads go through the page cache too. Load time unchanged |
| Reading the file sequentially just before the load (prefetch) | No change (9 s prefetch + 165 s load): the slow first load is not I/O |

## Proposed implementation (under test)

All in the `llamacpp_server` repository; the load mode stays `auto` (memory-mapped).

1. **Drop the model files from the page cache when the model is loaded or unloaded.** A small loop in
   `scripts/serve.sh`, started before the router, polls the router's `GET /models` every 2 s. The image has no
   `curl`, so it uses bash's `/dev/tcp`. When the model's state becomes `loaded` or `unloaded`, it calls
   `posix_fadvise(POSIX_FADV_DONTNEED)` on each `/models/*.gguf`, through `dd iflag=nocache count=0`. That needs no
   privileges and affects only those files, not the rest of the VM's cache. Pages a process still has mapped are
   not dropped.
2. **Keep the compiler cache across restarts.** A named Docker volume, `neo_cache`, mounted at
   `/root/.cache/neo_compiler_cache`.
3. **A `LOAD_MODE` setting** (`.env`, default `auto`) is written into the router's preset, with the reasons above
   for not using `dio`.

## Results so far

| | Before | With the change |
|---|---|---|
| Model files cached while loaded | 4.8 GB | 2.3 GB |
| Model files cached after unloading | 5.0 GB | 0–32 MB |
| First load after a container restart | 169 s | 12–14 s (the very first load ever still fills the cache: 169 s once) |
| Later loads | 15 s | 15 s |
| Answer speed (generation) | 24–39 t/s | 40–44 t/s (no loss; the spread is run-to-run) |

The 2.3 GB that stays while loaded is mapped by llama-server itself and read in place: the part of the model that
runs on the CPU (Gemma E4B keeps its per-layer embeddings there by design). It is not a copy, and it is not dropped.

## Checked after review

**Windows gets the memory back.** One load and unload cycle, read from Windows:

| | vmmemWSL | GPU shared | Windows free |
|---|---|---|---|
| Unloaded | 4,387 MB | 2,723 MB | 14,650 MB |
| Loaded (+8 s) | 12,752 MB | 8,099 MB | 6,482 MB |
| Unloaded (+8 s) | 5,002 MB | 2,781 MB | 11,740 MB |
| Unloaded (+70 s) | 4,601 MB | 2,768 MB | 14,764 MB |

Within about a minute of unloading, Windows' free memory is back where it started. WSL's `autoMemoryReclaim` is not
needed for this.

**The kernel cache survives `docker compose down` and `up`.** The next load took 12 s. The volume holds 31 MB.

**An unload followed at once by a load.** The watcher never saw the brief `unloaded` state, but it saw `loading` and
then `loaded`, and dropped the files then. Afterwards only the 2.3 GB the model maps was cached, the same as after a
normal load. A load takes at least 11 s, so a `loading` state is always seen.

## Open questions and risks

- **The watcher is a polling loop** in a shell script, reading HTTP through `/dev/tcp` every 2 s. It reads the first
  model's state, which is right while the router serves one model (`--models-max 1`, one preset). With several
  models, it would have to track each model's state by its id. A hook in llama.cpp's router (after load, after
  unload) would be cleaner; none exists that we know of.
- **The kernel cache volume** must follow driver and runtime updates. The runtime keys its entries by kernel and
  device, so a stale entry should be recompiled rather than reused. At 31 MB, its growth is not a concern; pruning it
  after a driver or image upgrade is enough.
- **The 2.3 GB on the CPU side.** It might be reduced or moved (other quantisations of the per-layer embeddings, or
  `--no-mmap` with the file then evicted). That's not measured, and it would change the model's memory, not remove
  a duplicate.
- **Other memory still to weigh:** the 1.0 GB vision projector is loaded with every Gemma load, though it's only
  needed when an image is sent. The KV cache (16K context, 1 slot) could be stored at 8 bits (`q8_0`).
