# 🧩 nod on a single server — Docker Compose, Traefik, Cloudflare Proxy, free OpenCode models

A complete, student-friendly lab: run [nod](https://nod.n8n.io) (an AI assistant you host yourself) on one
Ubuntu server, behind **Traefik v3** and the **Cloudflare proxy** (HTTPS in SSL mode **Full**), with models
served by our **OpenCode bridge** — free models only, no paid key.

Everything runs with Docker Compose. nod's own compose file is never edited: the extra services live in
`compose.override.yaml`.

```
                    Internet (HTTPS, valid Cloudflare edge cert)
                        │
                 ┌──────▼───────┐
                 │  Cloudflare  │  Proxied (orange cloud), SSL mode: Full
                 └──────┬───────┘
                        │  443/80 (ufw + DOCKER-USER allow Cloudflare IPs only)
                 ┌──────▼───────┐
                 │  Traefik v3  │  80 -> 443 redirect, default TLS on 443, HSTS + security headers
                 └──────┬───────┘
                        │  HTTP inside Docker network (nod has no host port)
        ┌───────────────▼─────────────────────────────────────────────┐
        │                    Docker network "outbound"                │
        │                                                             │
        │  ┌──────────┐   ┌──────────┐   ┌───────────┐  ┌──────────┐  │
        │  │   nod    │   │ postgres │   │ workspace │  │ browser  │  │
        │  │ :4310    │   │  :5432   │   │           │  │          │  │
        │  └────┬─────┘   └──────────┘   └───────────┘  └──────────┘  │
        │       │  OpenAI-compatible HTTP                             │
        │  ┌────▼──────────────────┐                                  │
        │  │  opencode-bridge      │                                  │
        │  │  :18387/v1 (no port)  │                                  │
        │  └────┬──────────────────┘                                  │
        └───────┼─────────────────────────────────────────────────────┘
                │ HTTPS (free tier, anonymous)
                ▼
        opencode.ai  →  DeepSeek V4.1 Flash Free
```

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
| **ufw** | Ubuntu's host firewall front end. | Keeps only SSH (22), Cloudflare-only 80/443, and the lab shell port open. |
| **IMDS block** | Rejects `169.254.169.254` in `DOCKER-USER` (persisted via `nod-firewall.service`). | Stops a compromised container from querying cloud instance metadata / IAM credentials. |

### 🧠 How a message flows

1. You open `https://nod.example.com` in a browser and sign in with `NOD_AUTH_TOKEN`.
2. Cloudflare terminates public HTTPS and forwards the request over TLS to Traefik on port 443.
3. Traefik adds security headers (HSTS, `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`) and proxies to `http://server:4310` on the internal Docker network.
4. nod sends an OpenAI-compatible request to `http://opencode-bridge:18387/v1/chat/completions`.
5. The bridge runs `opencode run --format json --model opencode/deepseek-v4.1-flash-free` in an empty, read-only workspace and returns the model reply.
6. The bridge calls `opencode.ai` anonymously: **free models only** (`--free-only` refuses paid models).

## ✅ Requirements

- Ubuntu 22.04 or 24.04, root access, 4 vCPU / 8+ GB RAM / 40+ GB disk (nod recommends 50 GB; 20 GB works if you build one image at a time and prune build cache between builds — `scripts/deploy.sh` does this automatically).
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

```bash
scp -r nod root@<server>:/opt/nod
```

### 3. Bootstrap the host (idempotent)

```bash
ssh root@<server> 'NOD_PUBLIC_URL=https://nod.example.com bash /opt/nod/scripts/bootstrap.sh'
```

This upgrades packages, installs Docker Engine + Compose v2 from Docker's official apt repo, enables
`unattended-upgrades`, configures `ufw` and `DOCKER-USER` (`nod-firewall.service`) to allow 80/443 only
from Cloudflare IP ranges and reject `169.254.169.254` from containers, clones nod at tag `nod-v0.10.3`,
runs nod's `setup.sh`, and writes `.env` with generated secrets (mode `600`).

### 4. Deploy

```bash
ssh root@<server> 'bash /opt/nod/scripts/deploy.sh'
```

`deploy.sh` builds each local image one at a time, prunes build cache after each build (keeping free disk
healthy on 20 GB roots), renders `traefik/dynamic.yml`, and brings the whole stack up with:

```bash
docker compose -f nod/deployment/self-host/compose.yaml -f compose.override.yaml \
  --env-file nod/deployment/self-host/.env up -d --wait
```

Pass `--up-only` to start without rebuilding already-built images, or `--fast` on larger disks.

### 5. Verify

```bash
ssh root@<server> 'bash /opt/nod/scripts/verify.sh https://nod.example.com'
```

It prints PASS/FAIL for: container health, public host listeners, port 4310 not published, Cloudflare-only
`NOD-EDGE` and IMDS `DOCKER-USER` rules, IMDS unreachable from a container, bridge `/v1/models` and chat
completion, public HTTPS through Cloudflare (`server: cloudflare` + `cf-ray` + valid edge TLS), nod
`/api/health`, and a real nod chat via the bridge.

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
| 2 | `ss -tlnp`: only 22, 80, 443 (+ lab shell) publicly listening | ✅ |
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

## 🔒 Security notes

- **One shared token = full access.** `NOD_AUTH_TOKEN` authenticates both the web UI and the API. Anyone
  with it can read every conversation and drive every connected tool. Rotate it in `.env` and re-run
  `deploy.sh --up-only`.
- **Research preview.** nod is n8n's research preview: expect breaking changes, and review
  [nod's documentation](https://nod.n8n.io/docs/) before placing sensitive data in it.
- **Read-only, non-root bridge with no host port.** `opencode-bridge` runs on a read-only rootfs with
  `cap_drop: [ALL]`, `no-new-privileges`, an empty workspace, no published ports, and every write/bash/web
  tool denied (`bridge/opencode.json`).
- **Cloudflare-only edge + IMDS block.** `ufw` and `DOCKER-USER` (`NOD-EDGE`) restrict ports 80/443 to
  Cloudflare IP ranges and reject `169.254.169.254` from containers, reapplied on boot by
  `nod-firewall.service`.
- **Traefik hardening.** Dashboard/API disabled (`--api=false`), read-only rootfs, `cap_drop: [ALL]`,
  HSTS and security response headers enforced via `traefik/dynamic.yml`.
- **Secrets never in Git.** `.env` is mode `600`, generated on the server; `.env.example` holds placeholders only.
- **Unattended upgrades** are enabled; schedule reboots when kernel updates require one.

## 📁 Layout

```
nod/
├── README.md                  # this file
├── .env.example               # placeholders only
├── .gitignore                 # ignores local secrets and logs
├── compose.override.yaml      # Traefik v3 + opencode-bridge, merged onto nod's compose
├── traefik/
│   └── dynamic.yml.tmpl       # Traefik router (tls: {}) and security-headers middleware
├── bridge/
│   ├── Dockerfile             # pinned OpenCode CLI + distroless python, non-root, read-only
│   ├── opencode.json          # tool policy: read-only, no bash/write/web
│   └── opencode_bridge.py     # byte-identical to opencode/hermes-desktop/opencode_bridge.py
└── scripts/
    ├── bootstrap.sh           # host base + Cloudflare-only firewall + IMDS block + nod clone + .env
    ├── deploy.sh              # one command: slim per-service build + prune + up + wait
    ├── verify.sh              # PASS/FAIL end-to-end checks
    └── teardown.sh            # down (optionally with volumes)
```

`bridge/opencode_bridge.py` is a copy of [`../opencode/hermes-desktop/opencode_bridge.py`](../opencode/hermes-desktop/opencode_bridge.py).
After changing the source, copy it across and run the self-check:

```bash
cp ../opencode/hermes-desktop/opencode_bridge.py bridge/opencode_bridge.py
BRIDGE_SELFCHECK=1 python3 bridge/opencode_bridge.py   # -> selfcheck ok
```
