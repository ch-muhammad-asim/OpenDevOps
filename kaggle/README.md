# 🚀 Free 32B OpenAI-Compatible LLM API on Kaggle (2× T4 + `llama.cpp` + Cloudflare Tunnel)

A hands-on, student-friendly guide to running **DeepSeek-R1-Distill-Qwen-32B-abliterated** (`Q4_K_M`, ~18.5 GiB) for free on Kaggle's **2× NVIDIA Tesla T4** GPUs, securing it with Bearer API key authentication, exposing it over a **Cloudflare Named Tunnel**, and plugging it into **OpenCode** on your own machine.

![Architecture: animated request path](docs/architecture.svg)

---

## 🧩 Technologies Used (One Line Each)

| Technology | What it is · Use case · Why chosen · Benefit |
|---|---|
| 📓 **Kaggle Notebooks + 2× T4** | Free hosted Jupyter environment with two ~15 GiB NVIDIA T4 GPUs (30 h/week); runs 30B-class models at zero cost; chosen over single-GPU free tiers because dual T4s give ~30 GiB combined VRAM; saves ~$1/hr in cloud GPU spend for personal experiments. |
| 📦 **GGUF** | Single-file binary format created for `llama.cpp`; stores quantized LLM weights + tokenizer + chat template metadata; chosen for fast mmap loading and wide community uploads; zero Python framework overhead or multi-shard config headaches. |
| 🗜️ **Quantization (`Q4_K_M`)** | 4-bit mixed-precision weight compression; shrinks a 32B FP16 model (~64 GB) down to ~18.5 GiB; chosen as the sweet spot between quality and size (below Q3 degrades noticeably); fits 32B models across 2× T4 while keeping most reasoning quality. |
| ⚡ **`llama.cpp` / `llama-server`** | High-performance C++/CUDA LLM engine with an OpenAI-compatible HTTP server; serves `/v1/chat/completions`, `/v1/models`, `/health`, and `/metrics`; chosen over Ollama because it natively enforces `--api-key` auth and multi-GPU `--tensor-split`; fast CUDA inference with built-in authentication. |
| 🧠 **Abliterated Models** | Models where the single refusal direction in weight space has been subtracted without full retraining; used for security research, creative writing, and studying alignment mechanics; chosen to understand how weight edits change behavior; **responsible-use note:** abliteration can hurt accuracy or increase hallucinations — use lawfully and verify outputs. |
| 🧠 **Qwen3-32B-abliterated** | 32B Qwen3 build with the refusal direction removed, shipped as `Q4_K_M` GGUF by `mradermacher`; the agent-grade option for OpenCode sessions that need `bash`, `read`, and `edit`; chosen because its chat template is built for tool calling; one `MODEL` switch swaps it in at identical VRAM, so agent work runs against a model designed for tools. |
| 🤗 **Hugging Face** | Public open-weight model hub; hosts verified community GGUF builds (e.g., `mradermacher`, `bartowski`, `unsloth`); chosen for direct Python downloads via `huggingface_hub` without requiring a token for public repos; swapping models is one `MODEL` setting in the download cell. |
| 🚇 **Cloudflare Tunnel (Named vs. Quick)** | Outbound-only encrypted tunnel daemon (`cloudflared`); exposes `127.0.0.1:8080` from inside Kaggle with zero inbound ports (Docker cannot run inside Kaggle, so `cloudflared` runs as a binary); **named** tunnels chosen over **quick** tunnels (`trycloudflare.com`) because named tunnels keep a permanent hostname across sessions; configure your client once and reuse it every run. |
| ☁️ **Cloudflare Proxy** | Orange-cloud DNS + global HTTPS edge in front of the tunnel; terminates public TLS with trusted certificates and absorbs junk traffic; chosen automatically with a proxied CNAME to `<tunnel-id>.cfargotunnel.com`; valid HTTPS with zero certificate management. |
| 🔐 **API Key Auth** | Bearer token check enforced by `llama-server` (`LLAMA_API_KEY` / `--api-key`); blocks unauthorized callers with HTTP `401`; chosen because a public hostname alone is discoverable; stops outsiders from burning your weekly Kaggle GPU quota. |
| 🗝️ **Kaggle Secrets** | Encrypted per-account key/value store injected via `kaggle_secrets.UserSecretsClient`; supplies `LLM_API_KEY` and `LLM_TUNNEL_TOKEN` at runtime; chosen so credentials never live in `.ipynb` files or logs; safe to share or version-control notebooks. |
| 💻 **Kaggle CLI** | Official command-line tool (`kaggle`) for pushing notebooks, checking quota, and managing datasets; automates notebook deployment from `kernel-metadata.json`; chosen over clicking through the web UI; repeatable, scriptable runs. |
| 🔌 **Kaggle MCP** | Official Model Context Protocol server (`https://www.kaggle.com/mcp`) with OAuth; lets coding assistants inspect quota, datasets, and notebook runs programmatically; chosen for streamlined notebook management; speeds up checking runs and resources. |
| 🛠️ **OpenCode** | Open-source terminal coding agent with pluggable OpenAI-compatible providers (`@ai-sdk/openai-compatible`); connects to `https://<your-hostname>/v1` using `{env:KAGGLE_LLM_API_KEY}`; chosen as a practical local client; lets you drive your Kaggle-hosted model straight from your terminal. |

---

## 🏗️ Architecture

1. **Kaggle 2× T4** runs the private notebook with Internet enabled (~30 GiB VRAM across two Tesla T4 cards).
2. **`llama-server` (`llama.cpp`, CUDA `sm_75`)** binds strictly to `127.0.0.1:8080`, splits layers `1,1` across both GPUs, and requires `Authorization: Bearer <LLM_API_KEY>`.
3. **`cloudflared`** runs in the background with `TUNNEL_TOKEN` passed via environment variable (never on the command line) and opens an outbound-only connection to Cloudflare's edge.
4. **Cloudflare edge (`https://<your-hostname>`)** terminates public HTTPS and routes traffic over the named tunnel to `http://127.0.0.1:8080`.
5. **OpenCode** (or any OpenAI-compatible client) sends requests to `https://<your-hostname>/v1` with the Bearer API key.

---

## 🔀 Choosing a Model

Set `MODEL` at the top of the download cell to choose which GGUF the session serves.

| Model | Best for | Tool calling | `Q4_K_M` size |
|---|---|---:|---:|
| DeepSeek R1 Distill 32B abliterated | reasoning, explanations | unreliable | 18.49 GiB |
| Qwen3-32B abliterated | OpenCode agent work (`bash`, `read`, `edit`) | built for tool calling | 18.40 GiB |

Both are 64-layer 32B models, so VRAM and the 16k `q8_0` KV cache are the same (~21 of 30 GiB).

---

## 📏 VRAM Fit Rule & Sizing Table

> **Rule of thumb:** `GGUF file size + ~3 to 3.5 GiB (16k q8_0 KV cache + CUDA buffers)` **must be under ~30 GiB** total VRAM on Kaggle 2× T4.
> Do not confuse Kaggle's **29 GB system RAM** with GPU VRAM — you have **2 × ~15 GiB VRAM**.
> Quantizing KV cache with `--cache-type-k q8_0 --cache-type-v q8_0` (requires `-fa on`) cuts a 32B model's 16,384-token KV cache from ~4.0 GiB (FP16) to ~2.13 GiB.

| Model Size | Quantization | GGUF Size | + Context (`-c 16384`, `q8_0` KV) | Fits 2× T4 (~30 GiB)? | Notes |
|---|---:|---:|---:|---|---|
| 2B–4B (e.g., Gemma 2B) | `Q4_K_M` / `Q8_0` | ~2–4 GiB | ~3–5 GiB | ✅ Easily (single GPU) | Great for quick smoke tests |
| 14B | `Q4_K_M` | ~9 GiB | ~11–12 GiB | ✅ Easily | Fast generation, huge context room |
| 27B (e.g., Qwen 27B) | `Q4_K_M` | ~16.8 GiB | ~19.5–21 GiB | ✅ Fits comfortably | Recommended sweet spot |
| **32B (this notebook)** | **`Q4_K_M`** | **18.49 GiB** | **~21.5–22.5 GiB** | **✅ Fits across 2× T4** | **Default in this repo (`--tensor-split 1,1`)** |
| 32B | `Q5_K_M` | 21.66 GiB | ~25–26 GiB | ⚠️ Tight | Watch VRAM headroom at 16k |
| 32B | `Q6_K` | 25.04 GiB | ~28–29 GiB | ❌ Too tight / OOM risk | Near 30 GiB ceiling; likely OOM at 16k |
| 32B | `Q8_0` | 32.43 GiB | >35 GiB | ❌ Does not fit | Exceeds 2× T4 VRAM |

---

## ⚡ Performance & Tuning

### Expected Startup & Throughput (2× Tesla T4, 32B `Q4_K_M`, 16k `q8_0` KV)

| Metric | Measured (first full run) | Notes |
|---|---|---|
| Cold start **without** cached build | ~41 min total (37.4 min compile + ~3 min download and load) | Compile is CPU-bound (4 vCPUs); run it once, then cache it |
| Cold start **with** cached `llama-cpp-cuda-t4` dataset | ~3–4 min total (estimate: skip compile + the ~3 min download and load measured above) | Not timed separately yet; download is 18.49 GiB from Hugging Face via `hf_xet` |
| Prompt processing speed (`prompt_per_second`) | ~56 tok/s on a short prompt | Short prompts understate it; long prompts batch better |
| Token generation speed (`predicted_per_second`) | ~9–11 tok/s | Varies a little with prompt length and load |
| VRAM used after load | ~10.6 GiB per T4 (~21.2 of 30 GiB) | Already includes the weights, the 16k `q8_0` KV cache and compute buffers; ~8.8 GiB stays free |

### Performance Tuning Flags (One Line Each)

| Flag | What it does · Why chosen · Benefit |
|---|---|
| `-DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES=75 -DGGML_NATIVE=OFF -DLLAMA_CURL=OFF -DCMAKE_BUILD_TYPE=Release` | Compiles `llama-server` in Release mode strictly for Tesla T4 (`sm_75`) without `libcurl` or host-specific CPU ISA assumptions; cuts compile time and produces a portable cached binary; reusable across Kaggle sessions with full CUDA optimization. |
| `-ngl 99 --split-mode layer --tensor-split 1,1` | Offloads all transformer layers evenly across both T4 GPUs; neither 15 GiB card can hold 18.49 GiB alone; uses the full ~30 GiB combined VRAM without CPU fallback. |
| `-fa on` | Explicitly enables CUDA Flash Attention kernels; required for quantized V cache and speeds up long-context attention; lower VRAM spikes and faster prefill at 16k context. |
| `--cache-type-k q8_0 --cache-type-v q8_0` | Quantizes K and V cache tensors from FP16 to 8-bit (`q8_0`); 16k FP16 KV cache uses ~4.0 GiB on 32B models; nearly halves KV VRAM (~2.13 GiB) with negligible quality loss. |
| `-c 16384` | Sets the context window to 16,384 tokens; OpenCode's system prompt and tool schemas can exceed 8,192 tokens; fits full coding sessions without silent truncation. |
| `--parallel 1` | Allocates a single inference slot; this endpoint serves one personal client at a time; avoids dividing the 16k context window or duplicating KV memory across idle slots. |
| `-b 2048 -ub 512` | Sets logical batch size to 2048 and micro-batch size to 512; balances prompt prefill parallelism against T4 compute-buffer VRAM; fast prompt ingestion without OOM spikes. |
| `--threads <physical_cores>` | Pins CPU helper threads to the VM's physical core count (detected from `/proc/cpuinfo`); oversubscribing hyperthreads adds scheduling contention; steadier tokenization and request handling. |
| `--jinja` | Enables GGUF Jinja chat templates and automatic parsing of the model's `<think>` reasoning; needed for OpenCode tool calling and `reasoning_content`; works out of the box with OpenCode streaming. |
| `--metrics` | Exposes Prometheus counters and throughput gauges on `/metrics` (still protected by `LLAMA_API_KEY`); lets the 5-minute heartbeat report real `prompt`/`gen` tok/s; live visibility without extra tooling. |
| `--no-webui` | Disables `llama-server`'s built-in static chat web UI; static UI assets bypass API-key auth by default; narrows the public attack surface to API routes only. |

---

## ✅ Prerequisites

- **Kaggle account with a verified phone number** — Kaggle requires phone verification (free, no credit card) before you can turn **Internet = On** inside a notebook.
- **Cloudflare account + DNS zone** (e.g., `example.com`) managed on Cloudflare.
- **Cloudflare API token** with **only** these two least-privilege permissions:
  - `Account › Cloudflare Tunnel › Edit`
  - `Zone › DNS › Edit`
- **Local tools**: `curl`, `jq`, `openssl` (or `python3`), **Kaggle CLI** (`kaggle` authenticated via `~/.kaggle/access_token` or `~/.kaggle/kaggle.json`), and **OpenCode**.

---

## 🚀 Step-by-Step Setup

### 1. Create the Cloudflare Named Tunnel + Proxied DNS Record

Store your Cloudflare API token in a mode-`600` file (never commit it), then run [`scripts/create-tunnel.sh`](scripts/create-tunnel.sh):

```bash
CF_ACCOUNT_ID="<your-cloudflare-account-id>" \
CF_ZONE="example.com" \
LLM_HOSTNAME="llm.example.com" \
CF_API_TOKEN_FILE="$HOME/.config/cloudflare/tunnel-dns.token" \
  ./scripts/create-tunnel.sh
```

What this script does (safely & idempotently):
- Creates (or reuses) a remotely managed tunnel named `kaggle-llm`.
- Configures tunnel ingress: `https://llm.example.com` → `http://127.0.0.1:8080` (with `http_status:404` catch-all).
- Creates (or updates) a **proxied** CNAME record `llm.example.com` → `<tunnel-id>.cfargotunnel.com`.
- Saves secrets to `$HOME/.config/kaggle-llm/` (directory mode `700`, files mode `600`, **nothing printed to stdout**):
  - `tunnel-token` → value for Kaggle Secret `LLM_TUNNEL_TOKEN`
  - `api-key` → random 64-hex-char Bearer key for Kaggle Secret `LLM_API_KEY`
  - `hostname` → `llm.example.com`

### 2. Add the Two Kaggle Secrets

In Kaggle's notebook editor (**Add-ons → Secrets**), add both secrets and toggle them **ON** for the notebook (if you do not see **Add-ons** in a narrow window, widen the browser window or open the `⋮` overflow menu):

| Secret Name | Source File |
|---|---|
| `LLM_TUNNEL_TOKEN` | `$HOME/.config/kaggle-llm/tunnel-token` |
| `LLM_API_KEY` | `$HOME/.config/kaggle-llm/api-key` |

> Tip: Copy values directly into your clipboard (for example with `xclip -sel clip < ~/.config/kaggle-llm/api-key` or `pbcopy < ...`) so secrets never appear in terminal scrollback.

### 3. Prepare Metadata & Push/Run the Notebook with Kaggle CLI

Copy the example metadata file and replace `<your-kaggle-username>` with your Kaggle username:

```bash
cp notebook/kernel-metadata.example.json notebook/kernel-metadata.json
# Edit notebook/kernel-metadata.json and replace <your-kaggle-username>
```

Upload the code to Kaggle without starting a run:

```bash
kaggle kernels push -p notebook --no-run
```

Then open the private notebook in the Kaggle editor and:
1. Confirm **Accelerator = GPU T4 x2** and **Internet = On**.
2. Open **Add-ons → Secrets** (widen the window or open the `⋮` overflow menu if **Add-ons** is hidden) and toggle ON `LLM_API_KEY` and `LLM_TUNNEL_TOKEN`.
3. Start the run from the editor with **Save Version → Save & Run All** (or **Run All** for an interactive session).

> ⚠️ A CLI push (`kaggle kernels push -p notebook`) detaches Kaggle Secrets, so tick them again after every push.

#### Speed up future runs by caching `llama-server`
The first run compiles `llama-server` with CUDA for Tesla T4 (`sm_75`, about 25–30 min, estimate — update after the first run) and saves `llama-server`, its `.so` files, and a `VERSION` file (commit hash + CUDA version) to `/kaggle/working/llama-bin/`.

> 📦 `/kaggle/working/llama-bin/` only exists **after** the run finishes — nothing is written there until the compile completes. For a build-only first run, set `SERVE_HOURS = 0` so the session ends as soon as the binary is cached.

1. **Download the kernel output and create the private dataset (first time)**:
   ```bash
   kaggle kernels output <your-kaggle-username>/deepseek-r1-32b-abliterated-tunnel -p ./kernel-out
   kaggle datasets init -p ./kernel-out/llama-bin
   # Edit ./kernel-out/llama-bin/dataset-metadata.json:
   #   "title": "llama.cpp CUDA T4"
   #   "id": "<your-kaggle-username>/llama-cpp-cuda-t4"
   kaggle datasets create -p ./kernel-out/llama-bin
   ```
   *(New datasets created with `kaggle datasets create` are **private** by default. To refresh the cache after a later rebuild, run `kaggle datasets version -p ./kernel-out/llama-bin -m "Rebuild llama-server"`.)*
2. **Attach the cached dataset** by adding it to `notebook/kernel-metadata.json` (or under **Add Input → Datasets** in the Kaggle UI):
   ```json
   "dataset_sources": ["<your-kaggle-username>/llama-cpp-cuda-t4"]
   ```
3. Subsequent sessions detect the cached binary, verify it with `--version`, print `VERSION`, and skip compilation automatically.

### 4. Configure OpenCode

Copy [`opencode/opencode.example.json`](opencode/opencode.example.json) into your OpenCode config (e.g., `~/.config/opencode/opencode.json` or your project's `opencode.json`), replace `<your-hostname>` with your actual hostname (e.g., `llm.example.com`), and export the API key from the mode-`600` file:

```bash
export KAGGLE_LLM_API_KEY="$(cat "$HOME/.config/kaggle-llm/api-key")"
opencode
```

Select the **Kaggle llama.cpp** model inside OpenCode: `tool_call: false` tells OpenCode not to offer its tools to **DeepSeek-R1-Distill-Qwen-32B-abliterated (Kaggle 2x T4)**, while **Qwen3-32B-abliterated (Kaggle 2x T4)** is set to `tool_call: true` and has much stronger tool calling — pick the Qwen3 model for agent tasks.

> Note: OpenCode wraps every request (TUI and `opencode run`) in a long agent prompt (about 9k tokens). A 32B distilled model sometimes drifts off-topic there; for plain questions, call the endpoint directly (`scripts/test-endpoint.sh` or `curl`) for cleaner answers.

> ⚠️ Tool calling with DeepSeek-R1-Distill is unreliable: in OpenCode it can write made-up command output (for example a fake `ls` listing) instead of asking OpenCode to run the tool. Use it for questions and reasoning, not for agent tasks that run commands or edit files — for those, serve `qwen3-32b` (`MODEL = "qwen3-32b"`) and select the **Qwen3-32B-abliterated** model.

> 💡 If OpenCode runs as a background service (`opencode service ...`), that service does not see variables exported in your shell. Read the key from the file instead: set `"apiKey": "{file:~/.config/kaggle-llm/api-key}"` in your config, then run `opencode service restart`.

---

## 🧪 Testing

Once Cell 6 prints `Tunnel connected!`, run [`scripts/test-endpoint.sh`](scripts/test-endpoint.sh) from your local PC:

```bash
./scripts/test-endpoint.sh
# Or override defaults explicitly:
LLM_HOSTNAME="llm.example.com" \
API_KEY_FILE="$HOME/.config/kaggle-llm/api-key" \
  ./scripts/test-endpoint.sh
```

When the notebook serves Qwen3, pass its alias too: `MODEL_ID=qwen3-32b-abliterated bash scripts/test-endpoint.sh`.

It verifies three things without ever printing your API key:
1. A request **without** an API key to `/v1/chat/completions` is rejected with **HTTP `401`**.
2. `GET /v1/models` with the Bearer key returns **HTTP `200`** and lists the served model alias (`deepseek-r1-32b-abliterated` or `qwen3-32b-abliterated`).
3. `POST /v1/chat/completions` with the Bearer key returns an answer and prints completion token count + tokens/sec.

---

## 🔒 Security Notes

- **Secrets never touch the notebook, repo, or logs**: `LLM_API_KEY` and `LLM_TUNNEL_TOKEN` are loaded exclusively via `kaggle_secrets.UserSecretsClient`, passed to `llama-server` (`LLAMA_API_KEY`) and `cloudflared` (`TUNNEL_TOKEN`) through process environment variables (never CLI flags), and never written to `/kaggle/working`.
- **URL + API key = your GPU quota**: Treat both your hostname and `LLM_API_KEY` as sensitive — anyone holding both can exhaust your 30 h/week Kaggle GPU quota.
- **Keep the notebook and binary-cache dataset private**: Always keep `"is_private": true` in `kernel-metadata.json`.
- **Key rotation**: Regenerate the API key any time by running `ROTATE_API_KEY=1 ./scripts/create-tunnel.sh`, then update `LLM_API_KEY` in Kaggle Secrets and restart the notebook.
- **Delete the tunnel when done**: When you finish experimenting, run `./scripts/delete-tunnel.sh` so no dormant DNS record or tunnel remains active.

---

## ⚠️ Limits & Honest Caveats

- **12-hour hard session cap & 30 h/week GPU quota**: Kaggle stops any session at 12 hours, and GPU quota counts down the entire time the keep-alive loop runs. Default `SERVE_HOURS` is `2` — interrupt the cell or stop the session as soon as you finish.
- **Ephemeral `/tmp` re-downloads**: The ~18.5 GiB GGUF file downloads fresh each session (and `llama.cpp` rebuilds unless you cache `/kaggle/working/llama-bin/` as a private Kaggle dataset).
- **No Docker inside Kaggle**: Docker cannot run inside Kaggle (`dockerd` fails on `iptables` and namespaces), so `cloudflared` runs as a standalone binary instead of a container.
- **Unpinned upstream builds**: The notebook downloads `cloudflared` from `releases/latest` without a version pin or checksum check and builds `llama.cpp` from the latest commit (recording the exact commit and CUDA version in `/kaggle/working/llama-bin/VERSION`). This is fine for learning, but pin a release tag/commit and verify checksums if you need reproducible builds.
- **Context window & KV quantization**: Default `-c 16384` with `--cache-type-k q8_0 --cache-type-v q8_0` and `-fa on` fits OpenCode's system prompt + tools comfortably on 2× T4; if you swap to a larger quant (`Q5_K_M`), reduce `-c` to `8192` if you hit VRAM limits.
- **Kaggle Terms of Service grey area**: Hosting persistent API servers or tunnels inside notebooks sits in a grey area of Kaggle's terms. Use this strictly for **personal learning and experiments**, never for production services or shared endpoints.
- **Abliterated model behavior**: Removing refusal directions can degrade accuracy, instruction adherence, or cause hallucinations instead of refusals. Always verify outputs and use models responsibly.

---

## 🩺 Troubleshooting

| Symptom | Likely Cause | Fix |
|---|---|---|
| `Missing Kaggle Secret 'LLM_API_KEY'` or `'LLM_TUNNEL_TOKEN'` | Secret not created or not toggled ON for this notebook | Open **Add-ons → Secrets** in Kaggle, add both secrets, toggle them ON, and re-run. |
| `Kaggle Secret ... could not be read (ConnectionError/HTTP 400)` | Secrets not attached to this notebook, or the run was started by a CLI push | Tick both secrets ON under **Add-ons → Secrets** and start the run from the editor (**Save Version → Save & Run All**). |
| Tunnel exists but no local `tunnel-id` file, or id mismatch | `$HOME/.config/kaggle-llm/tunnel-id` was deleted, or the name resolves to a tunnel that is not yours | Restore the `tunnel-id` file, or re-run `create-tunnel.sh` with `FORCE_REUSE=1` only if you own that tunnel. |
| `nvidia-smi` shows 0 or 1 GPU | Wrong accelerator selected in Session Options | Set **Accelerator = GPU T4 x2** (`"machine_shape": "NvidiaTeslaT4"` in `kernel-metadata.json`). |
| `hf_hub_download` or `git clone` fails with DNS/network error | Internet is disabled in Kaggle session | Verify your phone number on Kaggle, then switch **Internet = On**. |
| `llama-server` OOMs while loading | Model + KV cache exceeds ~30 GiB VRAM | Confirm 2× T4 is active, keep `-fa on --cache-type-k q8_0 --cache-type-v q8_0`, use `Q4_K_M` (18.49 GiB), or lower `-c 16384` to `-c 8192`. |
| `test-endpoint.sh` gets HTTP `502` or `530` | Tunnel not connected yet or Kaggle session ended | Check Cell 6 (`Registered tunnel connection`) and Cell 7 heartbeat; verify ingress points to `http://127.0.0.1:8080`. |
| `test-endpoint.sh` fails auth check (did not get `401`) | `LLAMA_API_KEY` not passed to `llama-server` | Re-run Cell 4 and confirm `LLM_API_KEY` is non-empty before opening the tunnel. |
| `create-tunnel.sh` returns Cloudflare `403` / auth error | Token missing required scopes | Recreate token with `Account › Cloudflare Tunnel › Edit` and `Zone › DNS › Edit`. |
| Slow build every run (about 35–40 min) | Cached binary dataset not attached | Save `/kaggle/working/llama-bin/` as private dataset `<your-kaggle-username>/llama-cpp-cuda-t4` and attach it. |
| CMake error `Target "ggml-cuda" links to: CUDA::cuda_driver` | Newer Kaggle images (CUDA 13) ship an empty toolkit `stubs/` folder | Already handled: the build cell finds `libcuda` in `/usr/local/nvidia/lib64` (or `cuda-*/compat`) and passes `-DCUDA_cuda_driver_LIBRARY`. |
| OpenCode says `Invalid API Key` while `test-endpoint.sh` passes | OpenCode's background service (`opencode serve --service`) does not see `KAGGLE_LLM_API_KEY` exported in your shell | Use `"apiKey": "{file:~/.config/kaggle-llm/api-key}"` in your OpenCode config and run `opencode service restart` (or use `opencode run --standalone ...`). |

---

## 🧹 Cleanup

1. **Stop the Kaggle session** (interrupt Cell 7 or click **Stop Session** in Kaggle) so GPU quota stops ticking.
2. **Delete the Cloudflare tunnel and proxied CNAME record**:
   ```bash
   CF_ACCOUNT_ID="<your-cloudflare-account-id>" \
   CF_ZONE="example.com" \
   LLM_HOSTNAME="llm.example.com" \
   CF_API_TOKEN_FILE="$HOME/.config/cloudflare/tunnel-dns.token" \
     ./scripts/delete-tunnel.sh
   ```
3. **Remove local secrets** (optional):
   ```bash
   rm -rf "$HOME/.config/kaggle-llm"
   ```
4. **Remove Kaggle Secrets**: Delete `LLM_TUNNEL_TOKEN` and `LLM_API_KEY` under **Add-ons → Secrets** if you no longer plan to run the notebook.
