# 🧩 nod on a single server — Docker Compose, Traefik, Cloudflare Proxy, free OpenCode models

A complete, student-friendly lab: run [nod](https://nod.n8n.io) (an AI assistant you host yourself) on one
Ubuntu server, behind **Traefik v3** and the **Cloudflare proxy** (HTTPS in SSL mode **Full**), with models
served by our **OpenCode bridge** — free models only, no paid key.

Everything runs with Docker Compose. nod's own compose file is never edited: the extra services live in
`compose.override.yaml`.

![nod architecture: animated request path](docs/architecture.svg)

The arrows are animated and numbered 1-6 in request order; the source is [`docs/architecture.drawio`](docs/architecture.drawio) (draw.io).

## 📚 What each piece is (plain words)

| Piece | What it is | Why it is here |
|---|---|---|
| **nod** | n8n's open-source, self-hosted AI assistant. One shared access token protects it. | The app you actually use. |
| **OpenCode** | An AI coding agent CLI. Its *free tier* (models ending in `-free`) needs no account or key. | Free model backend for the lab. |
| **OpenCode bridge** | A stdlib-only Python service (`bridge/opencode_bridge.py`) that speaks the **OpenAI API** (`/v1/models`, `/v1/chat/completions`) and answers each request by running `opencode run`. | nod speaks OpenAI-compatible HTTP, not a CLI. |
| **Docker Compose** | Declarative "these containers, these networks, these volumes". | One command builds and starts everything. |
| **Traefik v3** | Reverse proxy on ports 80/443 (dashboard disabled) that redirects HTTP to HTTPS, adds security headers/HSTS, and serves TLS with its built-in default certificate. | Single public entrypoint so nod never publishes a host port. |
| **Cloudflare proxy** | Orange-cloud DNS + CDN edge that hides the origin IP and terminates public HTTPS with a trusted certificate. | Gives visitors valid HTTPS without managing origin ACME certificates. |
| **Cloudflare SSL Full** | Cloudflare's TLS mode that encrypts traffic end-to-end (browser → Cloudflare → Traefik on 443) while accepting Traefik's built-in self-signed origin certificate. | Encrypted origin hop with zero ACME/DNS-01 token needed on the server. |
| **Cloudflare-only firewall** | `ufw` + `iptables` `DOCKER-USER` (`NOD-EDGE` chain) rules that allow ports 80/443 only from Cloudflare's published IP ranges. | Blocks direct hits to the origin IP even for Docker-published ports (which bypass `ufw`). |
| **ufw** | Ubuntu's host firewall front end. | Keeps only SSH (22), Cloudflare-only 80/443, and any optional `NOD_EXTRA_TCP_PORTS` open. |
| **IMDS block** | Rejects `169.254.169.254` in `DOCKER-USER` (persisted via `nod-firewall.service`). | Stops a compromised container from querying cloud instance metadata / IAM credentials. |

### 🧠 How a message flows

1. You open `https://nod.example.com` in a browser and sign in with `NOD_AUTH_TOKEN`.
2. Cloudflare terminates public HTTPS and forwards the request over TLS to Traefik on port 443.
3. Traefik adds security headers (HSTS, `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`) and proxies to `http://server:4310` on the internal Docker network.
4. nod sends an OpenAI-compatible request to `http://opencode-bridge:18387/v1/chat/completions`.
5. The bridge runs `opencode run --format json --model opencode/deepseek-v4.1-flash-free` in an empty, read-only workspace and returns the model reply.
6. The bridge calls `opencode.ai` anonymously: **free models only** (`--free-only` refuses paid models).

## ✅ Requirements

- **Ubuntu 22.04** (tested on 22.04; 24.04 expected to work, untested), root access, 4 vCPU / 8+ GB RAM, and **40 GB disk minimum recommended** (nod recommends 50 GB; `deploy.sh` prunes caches before and after builds and aborts early if free space on `/` is below 8 GB).
- A domain managed in Cloudflare with the **A** record **Proxied (orange cloud)** and zone SSL/TLS mode set to **Full**.
- Ports 22, 80, and 443 open in the cloud security group.
- No model API key and no OpenCode account.

## 🚀 Step by step

### 1. Point Cloudflare DNS at the server

Create a **Proxied (orange cloud)** **A** record in Cloudflare and ensure the zone SSL/TLS encryption mode is **Full**:

```
nod.example.com  A  <server-ipv4>  TTL auto  Proxy status: Proxied
```

With the Cloudflare API:

```bash
TOKEN=$(cat ~/creds/cloudflare/dns/api)
ZONE=$(curl -s -H "Authorization: Bearer $TOKEN" \
  "https://api.cloudflare.com/client/v4/zones?name=example.com" | jq -r '.result[0].id')
curl -s -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  --data '{"type":"A","name":"nod","content":"<server-ipv4>","ttl":1,"proxied":true}' \
  "https://api.cloudflare.com/client/v4/zones/$ZONE/dns_records"
```

### 2. Copy this folder to the server

Use `rsync` (not `scp -r`, which nests a second copy inside `/opt/nod/nod` on re-runs):

```bash
rsync -a nod/ root@<server>:/opt/nod/
```

### 3. Bootstrap the host (idempotent)

```bash
ssh root@<server> 'NOD_PUBLIC_URL=https://nod.example.com bash /opt/nod/scripts/bootstrap.sh'
```

On re-runs you can omit `NOD_PUBLIC_URL`: `bootstrap.sh` reuses the existing value from `.env` (and aborts on a first run if `NOD_PUBLIC_URL` is unset). If your host needs an extra management TCP port kept open in `ufw`, pass `NOD_EXTRA_TCP_PORTS=<port>` (default empty).

`bootstrap.sh` upgrades packages, installs Docker Engine + Compose v2 from Docker's official apt repo, enables `unattended-upgrades`, configures `ufw` (idempotently, without resetting) and fail-closed `DOCKER-USER` (`nod-firewall.service`, ordered `Before=docker.service` without `iptables-persistent`) to allow 80/443 only from Cloudflare IP ranges and reject `169.254.169.254` from containers, schedules weekly Cloudflare IP range refreshes (`nod-cf-refresh.timer`) and daily backups (`nod-backup.timer`, keeping 7 under `/var/backups/nod` mode `700`), optionally disables SSH password authentication when `NOD_SSH_DISABLE_PASSWORD=1` is set and `/root/.ssh/authorized_keys` is present, clones nod at tag `nod-v0.10.3`, runs nod's `setup.sh`, and writes `.env` with generated secrets (mode `600`).

### 4. Deploy

```bash
ssh root@<server> 'bash /opt/nod/scripts/deploy.sh'
```

`deploy.sh` prunes dangling images and build cache before and after builds, checks for at least **8 GB free** on `/` before building (**40 GB disk recommended**), builds each local image one at a time, refreshes `traefik/dynamic.yml.tmpl` and renders `traefik/dynamic.yml`, and brings the whole stack up with:

```bash
docker compose -f nod/deployment/self-host/compose.yaml -f compose.override.yaml \
  --env-file nod/deployment/self-host/.env up -d --wait
```

Pass `--up-only` to start without rebuilding already-built images, or `--fast` on larger disks.

### 5. Verify

```bash
ssh root@<server> 'bash /opt/nod/scripts/verify.sh [--skip-chat] https://nod.example.com'
```

It prints PASS/FAIL/SKIP for: expected vs running services and container health, public host listeners, port 4310 not published, `DOCKER-USER -> NOD-EDGE` jump + Cloudflare IPv4 ACCEPT count + IMDS rule, IMDS unreachable from a container (with a `1.1.1.1:443` positive egress control), bridge `/v1/models` and chat completion (skippable with `--skip-chat`), public HTTPS through Cloudflare (`server: cloudflare` + `cf-ray` + valid edge TLS; `403 cf-mitigated` datacenter challenges report `SKIP`), nod `/api/health`, and a real nod chat via the bridge.

> Note: If Cloudflare Bot Fight Mode challenges `curl` from a cloud datacenter IP (HTTP 403), run the public
> `curl -sI https://nod.example.com/`, `/api/health`, and `/api/messages` checks from your workstation.

### 6. Sign in to nod

```bash
ssh root@<server> "grep '^NOD_AUTH_TOKEN=' /opt/nod/nod/deployment/self-host/.env"
```

Open `https://nod.example.com` and sign in with the token. The token grants **full access** to the
assistant — treat it like a password and keep it out of Git and chat logs.

## 🧪 Verification checks

| # | Check | Result |
|---|---|---|
| 1 | All containers `healthy` / `running` | ✅ |
| 2 | `ss -tlnp`: only 22, 80, 443 (+ any configured `NOD_EXTRA_TCP_PORTS`) publicly listening | ✅ |
| 3 | nod port 4310 not published on host (`ports: !reset []`) | ✅ |
| 4 | Direct hit on `<server-ipv4>:443` from non-Cloudflare IP blocked | ✅ |
| 5 | `https://nod.example.com/` returns `200` via Cloudflare (`server: cloudflare`, `cf-ray`, valid TLS, HSTS + security headers) | ✅ |
| 6 | Bridge `/v1/models` lists free models (`opencode/deepseek-v4.1-flash-free` first) | ✅ |
| 7 | Bridge `/v1/chat/completions` answers with DeepSeek V4.1 Flash Free | ✅ |
| 8 | nod `/api/health` returns `200` with bearer token | ✅ |
| 9 | Real chat through nod `/api/messages` answers via the bridge | ✅ |
| 10 | `169.254.169.254` (IMDS) unreachable from a container | ✅ |
| 11 | `docker compose config` validated without saving secrets to files | ✅ |

## 🔧 Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Cloudflare 525 / 526 error | Zone SSL mode is `Full (strict)` with Traefik's self-signed cert | Use Cloudflare SSL mode **Full**, or mount a Cloudflare Origin Certificate in Traefik |
| `curl` from the server itself gets HTTP 403 `cf-mitigated: challenge` | Cloudflare Bot Fight Mode challenges datacenter IPs | Run public HTTPS checks from your workstation instead of the origin VM |
| `This host is not permitted.` in nod | `NOD_PUBLIC_URL` does not match the browser's host | Set `NOD_PUBLIC_URL` to the exact origin (`https://nod.example.com`, no trailing slash) and re-run `deploy.sh --up-only` |
| nod: "Configure an agent provider before starting a conversation" | `LLM_PROVIDER`/`OPENAI_COMPATIBLE_BASE_URL` not loaded, or the bridge is unhealthy | Check `docker compose ... ps` and `docker compose ... logs opencode-bridge` |
| Bridge returns 503/429 | OpenCode free tier is rate-limited or a model rotated | Retry later, or switch `LLM_MODEL` to another `*-free` ID from `/v1/models` |
| `docker compose` fails with "no space left on device" | Small root disk + Docker build cache | Run `docker builder prune -af && docker image prune -f`, then re-run `deploy.sh` |
| Containers reach `169.254.169.254` or direct origin 443 works after Docker restart | Docker recreated `DOCKER-USER` | Run `systemctl restart nod-firewall.service` |

## ⚖️ nod vs Hermes Agent

Both projects can run self-hosted on your own Linux box, but they solve different problems.

| Dimension | 🧩 nod (n8n Labs) | 🪽 Hermes Agent (Nous Research) |
|---|---|---|
| **What it is** | One personal assistant per owner in a single ongoing thread (early preview). | CLI/TUI-first autonomous agent with a messaging gateway and learning loop. |
| **Licence** | Apache 2.0. | MIT. |
| **Interface** | Web app and desktop app. | Terminal CLI/TUI, Hermes Desktop, and messaging gateway. |
| **Channels** | Web, desktop, Telegram, and WhatsApp merged into one conversation. | One gateway bridging Telegram, Discord, Slack, WhatsApp, Signal, and email. |
| **Models** | Any configured OpenAI-compatible, Anthropic, or OpenRouter provider (tool calling required for nod's tools). | Any model provider (OpenRouter, OpenAI-compatible, Anthropic, local, custom endpoints). |
| **Tools / sandbox** | Dedicated sandboxed Linux workspace container (unprivileged user) plus a separate browser container you can take over. | 6 terminal backends (local, Docker, SSH, Modal, Daytona, Vercel Sandbox), MCP, and research/trajectory tooling. |
| **Memory & skills** | Editable memory notes, archive, and skills stored per owner in Postgres. | Self-improving learning loop: agent-curated memory, auto-created skills that improve over time, and FTS5 session search. |
| **Schedules** | Built-in schedules, background tasks, and nudges. | Built-in cron scheduler and subagents. |
| **Apps** | Connected SaaS apps (Gmail, Calendar, Slack, Notion, Linear via Composio) plus MCP servers, APIs, and CLIs. | MCP servers and custom skills/tools. |
| **Remote servers (SSH / Docker)** | **No** by design: workspace container has no Docker socket, no SSH access, and blocks private/metadata IPs. | **Yes**: SSH and Docker terminal backends can run commands directly on hosts you grant access to. |
| **Safety controls** | Server-side Trust checks before sends/posts/deletes and browser/app actions (workspace commands run in nod's isolated workspace without a Trust check and can reach the public internet), Vault keeping secrets out of the model, monthly spending limit, usage record, and workspace network firewall blocking private/metadata IPs. | Command-approval allowlist, configurable tool guardrails, and isolated sandbox backends when selected. |
| **Best for** | Day-to-day personal productivity, connected SaaS workflows, and a guarded browser/workspace assistant. | DevOps/SRE automation, terminal-heavy engineering, multi-host operations, and agent research. |

### ✨ Benefits of self-hosting nod

- 🛡️ **Strict trust boundary for external actions**: server-side Trust checks gate sends, posts, deletes, and browser/app steps (while workspace commands run inside nod's isolated workspace without a Trust check and can reach the public internet), and Vault keeps credentials out of prompts.
- 🌐 **Interactive browser container**: nod runs a separate browser container you can take over live for logins without handing passwords to the model.
- 💬 **One unified inbox**: web, desktop, Telegram, and WhatsApp feed one continuous personal thread with editable memory and schedules.
- 💸 **Spend and data control**: your database, workspaces, usage record, and monthly spending limit stay on your own host.
- 🧱 **Network-isolated workspace**: the workspace firewall blocks private networks and cloud metadata (`169.254.169.254`) automatically.

### 🧭 When Hermes is the better choice

- 🖥️ **You need real shell, SSH, or Docker access** across VMs, containers, or clusters via its 6 terminal backends.
- 🧠 **You want a self-improving engineering loop** with auto-created skills, FTS5 session search, subagents, and trajectory tooling.
- ⌨️ **You live in the terminal** and prefer a CLI/TUI-first workflow with Discord, Slack, Signal, or email gateway support.
- 📜 **You need an MIT-licensed stack** ready for custom automation and research pipelines today.

### 🧪 Can nod do what Hermes does?

Short answer: **partially for personal tasks, and not for host/Docker ops by design.**

The FAIL results below were measured on `nod-v0.10.3` with the **earlier** bridge before OpenAI tool-calling emulation was added. OpenAI tool calling (`tool_calls`, parallel calls, `tool_choice`, SSE chunks, and HTTP `429`/`502` error mapping) is now implemented and unit-tested in `bridge/opencode_bridge.py`; workspace command execution (item 3) has been verified live, while live re-tests of items 2 and 4–7 are pending:

| # | Capability tested | Result | Why (honest observation) |
|---|---|---|---|
| 1 | Chat answer via free OpenCode bridge | ✅ **PASS** | Answered `chat-ok.` at `$0` cost via `opencode/deepseek-v4.1-flash-free`. |
| 2 | Workspace files (create & read `notes.txt`) | ❌ **FAIL** | Measured before tool calling was added: the earlier bridge did not forward OpenAI `tool_calls` to nod's workspace container (live re-test pending quota reset). |
| 3 | Workspace command (`uname -sr`, `whoami`, `pwd`) | ✅ **PASS** | Verified live after adding tool calling and the `120,000`-char prompt budget: bridge emitted `result=tool_calls` and nod returned real workspace output. |
| 4 | Web research (latest Traefik v3 release + URL) | ❌ **FAIL** | Measured before tool calling was added: the earlier bridge denied `webfetch` and did not relay nod's web tools (live re-test pending quota reset). |
| 5 | Browser (`https://example.com` title) | ❌ **FAIL** | Measured before tool calling was added: nod's browser container was running, but the earlier bridge could not invoke nod's browser tool (live re-test pending quota reset). |
| 6 | Memory (save & recall `favourite editor = vim`) | ❌ **FAIL** | `/api/memory` confirmed `saving: true`, but no memory-write tool call ran on the earlier bridge; recall then failed because the daily OpenCode free quota ran out on the long thread (live re-test pending reset). |
| 7 | Schedule (daily 08:00 UTC reminder) | ❌ **FAIL** | Failed because the daily OpenCode free quota ran out on the long thread; `/api/schedules` confirmed no schedule was created (live re-test pending reset). |
| 8 | Remote ops (`list docker containers on this server`) | ❌ **FAIL (by design)** | Even with tool calling enabled, nod has no Docker socket or SSH access to the host by design. |

**Key takeaway:** The OpenCode bridge now emulates OpenAI tool calling by packing compact, budgeted tool schemas into the prompt, JSON-encoding conversation turns, asking the model for a single JSON `tool_calls` / `content` object, validating and retrying once, and returning standard `tool_calls` (including SSE chunks) so nod executes actions inside its own sandboxed workspace—never inside the bridge. Inside nod, external sends/posts/deletes and browser/app actions go through server-side Trust checks, whereas workspace commands run in nod's isolated workspace container without a Trust check and can reach the public internet (private/metadata IPs remain blocked). Practical limits on the free tier are: (1) a free model may occasionally pick the wrong tool or malformed JSON (falling back to unwrapped text after one retry), (2) the OpenCode free tier enforces a daily usage limit (surfaced cleanly as HTTP `429`), and (3) tool prompts default to a `120,000`-character budget configurable via `OPENCODE_BRIDGE_TOOL_PROMPT_BUDGET` (keeping the latest user message intact, dropping older turns first, and truncating each tool result to ~4,000 chars). Even with tool calling enabled, there is no Docker socket or SSH access to the host by design.

### 🔐 How to give nod safe server access

Do **not** drop raw SSH private keys or mount `/var/run/docker.sock` into nod's workspace container—that breaks nod's sandbox boundary.

Instead, expose a **small read-only MCP server** on an internal network with a strict **allowlist of commands** (for example: `docker ps`, `df -h`, `systemctl status`, or read-only log tails), authenticated via nod's **Vault** so tokens stay out of the model context, and let nod's **Trust** checks gate any state-changing action.

### 📚 Sources

- [What is nod](https://nod.n8n.io/docs/get-started/what-is-nod/) · [nod Architecture](https://nod.n8n.io/docs/how-it-works/architecture/) · [Sandbox and Browser](https://nod.n8n.io/docs/how-it-works/sandbox-and-browser/)
- [nod Security Model](https://nod.n8n.io/docs/trust/security-model/) · [Trust Approvals](https://nod.n8n.io/docs/trust/approvals/) · [Vault](https://nod.n8n.io/docs/trust/vault/) · [MCP, APIs, and CLIs](https://nod.n8n.io/docs/connect/mcp-api-cli/)
- [nod Self-Host Guide](https://nod.n8n.io/docs/deploy/self-host/) · [n8n-io/nod repository (`nod-v0.10.3`)](https://github.com/n8n-io/nod/tree/nod-v0.10.3)
- [NousResearch/hermes-agent repository & README](https://github.com/NousResearch/hermes-agent) · [Hermes Agent documentation](https://hermes-agent.nousresearch.com/docs/)

## 💾 Backups and restore

`bootstrap.sh` enables `nod-backup.timer` (daily at `03:00 UTC`), which runs nod's upstream `backup.sh` into `/var/backups/nod/<timestamp>` (directory mode `700`) and keeps the 7 newest backups. **Expect a brief daily pause at `03:00 UTC` (typically 30–90 seconds):** upstream `backup.sh` stops `server`, `browser`, and `workspace` while dumping PostgreSQL and archiving volumes so snapshots are consistent, then starts them back up automatically. Each backup includes `.env` (with `NOD_VAULT_KEY` and `NOD_AUTH_TOKEN`), `source-commit`, `postgres.dump`, and archives of `server-data`, `workspace-data`, `workspace-tools`, and `browser-data`.

To restore onto a fresh nod checkout at the matching `source-commit` (with no existing `.env`):

```bash
cd /opt/nod/nod/deployment/self-host
sh restore.sh /var/backups/nod/<timestamp> nod-server
bash /opt/nod/scripts/deploy.sh --up-only
```

Keep off-host copies of `/var/backups/nod` if the data matters—losing `NOD_VAULT_KEY` permanently loses encrypted Vault credentials.

## 🔒 Security notes

- **One shared token = full access.** `NOD_AUTH_TOKEN` authenticates both the web UI and the API. Anyone
  with it can read every conversation and drive every connected tool. Rotate it in `.env` and re-run
  `deploy.sh --up-only`.
- **Research preview.** nod is n8n's research preview: expect breaking changes, and check
  [nod's documentation](https://nod.n8n.io/docs/) before placing sensitive data in it.
- **Read-only, non-root bridge with no host port.** `opencode-bridge` runs on a read-only rootfs with
  `cap_drop: [ALL]`, `no-new-privileges`, an empty workspace, no published ports, and every write/bash/web
  tool denied (`bridge/opencode.json`).
- **Cloudflare-only edge + IMDS block.** `ufw` and `DOCKER-USER` (`NOD-EDGE`) restrict ports 80/443 to
  Cloudflare IP ranges and reject `169.254.169.254` from containers, reapplied on boot by
  `nod-firewall.service` (`Before=docker.service`, installing the IMDS reject first and retrying via
  `Restart=on-failure` / `RestartSec=5` if the default route is not ready yet) and refreshed weekly by
  `nod-cf-refresh.timer` (updating current range files only after applying cleanly). On bootstrap,
  `bootstrap.sh` enables `ufw` (after allowing SSH and Cloudflare ranges) and then removes pre-existing
  broad `Anywhere` (IPv4 and IPv6) `ALLOW` or `LIMIT` rules covering ports 80/443 (including port lists
  like `80,443/tcp`, port ranges covering 80/443 like `80:90/tcp`, `on <iface>` web-port rules, blanket
  unscoped `Anywhere` rules, and standard `Nginx`/`Apache`/`WWW` profiles), printing each removed rule.
  Interface-scoped blanket rules (such as `Anywhere on tailscale0`) are kept; destination-IP-scoped rules
  and custom third-party `ufw` application profiles are not detected automatically, so check `ufw status numbered`.
  If `sshd` listens on a non-22 port, add that port to `NOD_EXTRA_TCP_PORTS` before running `bootstrap.sh`.
- **Host IMDSv2 (AWS console).** Container IMDS access is blocked by `DOCKER-USER`, but the host itself
  still answers IMDSv1 unless you enforce **IMDSv2 with hop limit 1** on the EC2 instance in the AWS
  console or CLI (`aws ec2 modify-instance-metadata-options --http-tokens required --http-put-response-hop-limit 1`).
- **Why Cloudflare SSL mode Full + Traefik self-signed is used here.** Origin ports 80/443 drop every
  non-Cloudflare IP at the firewall, so traffic from Cloudflare to Traefik is encrypted end-to-end without
  storing a Cloudflare DNS API token on the server. For stricter origin verification, switch to Cloudflare
  SSL mode **Full (strict)** and mount a Cloudflare Origin Certificate in Traefik.
- **SSH hardening (opt-in).** Set `NOD_SSH_DISABLE_PASSWORD=1` (default `0`, off) only **after** verifying
  key-based SSH login works for every user account you need—otherwise password-only users will be locked
  out. When enabled and `/root/.ssh/authorized_keys` is non-empty, `bootstrap.sh` writes
  `/etc/ssh/sshd_config.d/10-nod-hardening.conf` (keeping a backup at `/etc/ssh/sshd_config.bak.nod` and
  validating with `sshd -t` before reloading).
- **Traefik hardening.** Dashboard/API disabled (`--api=false`), read-only rootfs, `cap_drop: [ALL]`,
  HSTS and security response headers enforced via `traefik/dynamic.yml`.
- **Never save or paste non-quiet `docker compose config` output.** Running `docker compose config`
  without `--quiet` prints resolved secrets from `.env` (`NOD_AUTH_TOKEN`, `NOD_VAULT_KEY`,
  `NOD_POSTGRES_PASSWORD`, `OPENCODE_BRIDGE_API_KEY`). Scripts only run `config --quiet`.
- **Secrets never in Git.** `.env` is mode `600`, generated on the server; `.env.example` holds placeholders only.
- **Unattended upgrades** are enabled; schedule reboots when kernel updates require one.

## 📁 Layout

```
nod/
├── README.md                  # this file
├── .env.example               # placeholders only
├── .gitignore                 # ignores local secrets and logs
├── compose.override.yaml      # Traefik v3 + opencode-bridge, merged onto nod's compose
├── docs/
│   ├── architecture.drawio    # editable architecture diagram source
│   ├── architecture.png       # rendered architecture diagram (PNG)
│   └── architecture.svg       # rendered architecture diagram (SVG)
├── traefik/
│   └── dynamic.yml.tmpl       # Traefik router (tls: {}) and security-headers middleware
├── bridge/
│   ├── Dockerfile             # digest-pinned base images + OpenCode CLI, non-root, read-only
│   ├── opencode.json          # tool policy: read-only, no bash/write/web
│   ├── opencode_bridge.py     # OpenAI-compatible HTTP bridge to the OpenCode CLI (with tool calling)
│   └── test_opencode_bridge.py # stdlib unit tests for tool calling, prompt budget, SSE, and 429/502
└── scripts/
    ├── bootstrap.sh           # host base + fail-closed firewall + IMDS block + timers + nod clone + .env
    ├── deploy.sh              # one command: prune + 8 GB check + slim per-service build + up + wait
    ├── verify.sh              # PASS/FAIL/SKIP checks (--skip-chat supported; runs IMDS container)
    ├── teardown.sh            # down (optionally with volumes)
    └── test_ufw_parser.sh     # unit tests for bootstrap.sh's broad 80/443 ufw rule parser
```

Verify the bridge's unit tests and offline self-check at any time:

```bash
python3 -m unittest discover -s bridge -p 'test_*.py' -v
BRIDGE_SELFCHECK=1 python3 bridge/opencode_bridge.py   # -> selfcheck ok
```
