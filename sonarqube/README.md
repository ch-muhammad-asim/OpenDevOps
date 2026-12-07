# 🧪 SonarQube Community Build on GKE — Multi-Branch QA POC

Proof of Concept evaluating whether **free SonarQube Community Build** (deployed on GKE via the official SonarSource Helm chart) can support a **multi-branch feature-QA -> fix -> merge-to-`development` workflow** across Java, NestJS, Python, and Go microservices without purchasing Developer or Enterprise Edition.

![Architecture: SonarQube POC on GKE](docs/architecture.svg)

---

## 📌 Result (measured 2026-12-07)

**Yes — but not with native branches.** Community Build rejects `sonar.branch.name`
("Developer Edition or above is required"). The free route is **one project per branch**
(`projectKey = <app>-<branch>`), and this POC ran the full feature -> fail -> fix -> merge cycle with it.

Verified on SonarQube **26.12.0.136340** (community), chart **2026.5.1008**, GKE **1.36.4**, 4 apps, 19 analyses stored (+1 rejected native-branch attempt).

| | |
|---|---|
| ✅ Works free | Quality Gates, issue review, per-branch projects, merge-to-`development` |
| ❌ Not available | Branch analysis, PR decoration — Developer Edition and above |
| ⚠️ Operational cost | Accepted/false-positive decisions **do not carry across** branch projects — re-triage per branch |
| ⚠️ Coverage gap | **Go has 0 vulnerability rules on the tested server (26.12)**; TypeScript security rules are not all active by default |

Full evidence, per-scan results and the language rule inventory: **[POC-RESULTS.md](POC-RESULTS.md)**.

---

## 🧩 Technologies Used (One Line Each)

| Technology | What it is · Use case · Why chosen · Benefit |
|---|---|
| ☁️ **GKE (Google Kubernetes Engine)** | Managed Kubernetes control plane and node pools; hosts SonarQube, PostgreSQL and the four sample apps; chosen because the target platform is GKE and it gives a real cluster in minutes; no control-plane operations for a short POC. |
| 🕸️ **GKE Dataplane V2 (Cilium)** | eBPF-based dataplane with built-in Kubernetes NetworkPolicy enforcement and flow logging; enforces the pod-level isolation this POC demonstrates; chosen because it ships with GKE and makes policies real rather than declarative-only; observable, enforceable segmentation. |
| 🖥️ **Container-Optimized OS (COS)** | Google's hardened, minimal node OS with a read-only root and auto-updates; host OS for all three nodes; chosen because it is the GKE default and removes a whole class of node-level drift; fewer packages and no manual patching. |
| 📦 **Artifact Registry** | Google's private Docker registry; stores the four sample-app images; chosen over a public registry because the images are POC-specific and the cluster is in the same project; images are pulled privately and pinned by digest. |
| ⛵ **Helm** | Kubernetes package manager with versioned, values-driven releases; installs the official SonarSource chart that ships SonarQube plus its Elasticsearch search node; chosen over hand-written manifests because the chart encodes the required init containers and probes; reproducible, upgradable deployment. |
| 🔍 **SonarQube Community Build** | Free static-analysis server (`edition=community`, version `26.12.0.136340`); the system under test — it stores projects, runs the Quality Gate and records issue reviews; chosen because the question was whether the free edition can carry a branch workflow; no licence or trial required. |
| 🐘 **PostgreSQL 16** | Relational database backing SonarQube's project, issue and analysis metadata; the only stateful dependency of the server; chosen as an explicit StatefulSet on a PVC instead of the chart's bundled database; data survives pod restarts and the layout is inspectable. |
| 🔬 **SonarScanner CLI (Docker)** | Official containerised scanner (`sonarsource/sonar-scanner-cli:11`) that uploads an analysis report; invoked once per branch/project key by `run_scan`; chosen over local installs so the Java/Maven/Python/Go toolchains stay reproducible; the same scanner on any machine with Docker (note: `:11` is a floating major tag, so pin a digest for fully repeatable scans). |
| ✅ **Quality Gates** | Per-project pass/fail policy evaluated after every analysis (`POC-Strict-Overall`, 3 overall-code conditions); decides whether a branch is green or red; chosen over manual issue browsing because it turns "is this branch safe?" into one API-checkable status; machine-enforceable merge signal. |
| 🚧 **Kubernetes NetworkPolicies** | Pod-level L3/L4 allow-lists enforced by the dataplane; restrict PostgreSQL to SonarQube, default-deny `sample-apps` ingress, and open the SonarQube web port only to pods in its own namespace (probes and `kubectl port-forward` still work without extra rules on Dataplane V2); chosen over node firewalls because the threat model is pod-to-pod; least privilege without touching the VPC. |
| 🛡️ **Pod Security Standards (restricted)** | Built-in admission labels (`pod-security.kubernetes.io/enforce`); `sample-apps` enforces `restricted`, while `sonarqube` has no Pod Security enforcement label (privileged init container required: the chart's `init-sysctl` sets `vm.max_map_count` for Elasticsearch); chosen over a custom admission policy because it is one label per namespace; weak workloads are rejected at apply time. |
| 🏗️ **Docker multi-stage builds** | Build stages that compile the app and a slim runtime stage that ships only the artefact; three of the four images (Java, NestJS, Go) use multi-stage builds (Maven -> JRE, npm build -> node, Go static binary); Python is a single stage; chosen to keep runtime images small and free of build toolchains; smaller pulls and less attack surface. |
| ☕ **Java 21 + Maven** | LTS JVM and the standard build tool (`mvn test-compile` before each Java scan); the Java sample service plus the scanner's bytecode analysis input; chosen because SonarQube's Java analyser needs compiled classes; realistic Java coverage including SQLi and weak-hash rules. |
| 🟢 **NestJS / TypeScript** | Node.js framework and typed superset compiled by `tsc`; the TypeScript sample service scanned by the TypeScript analyser; chosen as a representative modern Node backend; exercises the TypeScript rule set, including its rule-activation gaps. |
| 🐍 **Python 3.12 / Flask** | Minimal WSGI web framework on the Python sample service; exercises the Python analyser (CSRF, weak hash, bind-to-all-interfaces rules); chosen for the smallest possible service that still triggers real security rules; fast scans with clear rule mapping. |
| 🐹 **Go 1.23 (`net/http`)** | Compiled, statically linked standard-library HTTP service; the Go sample service with MD5 and shell-injection flaws; chosen to test whether Go security rules exist at all; the measurement that produced the 0-rule finding. |
| 🔌 **`kubectl port-forward`** | Streams a local TCP port to a Service through the Kubernetes API server; the only access path to the SonarQube UI/API and to the sample apps' `/health`; chosen over LoadBalancer/Ingress to avoid a load balancer, public IP and certificate; nothing is exposed outside the cluster. |
| ☁️ **gcloud CLI** | Google Cloud command-line client; called by `infra/create-cluster.sh`, `deploy-all.sh` and `teardown.sh` to create/delete the cluster and Artifact Registry repository and to read image digests for digest-pinned deploys; chosen because it is scriptable; the scripts are idempotent, so one script reproduces or tears down the environment. |
| ⎈ **kubectl** | Kubernetes CLI; applies manifests, waits for rollouts, opens port-forwards and backs `verify.sh`; chosen because it is the standard client and needs nothing in the cluster; every check a student runs is a plain `kubectl` command. |
| 🐚 **Bash** | Bash 4+ (associative arrays, `set -euo pipefail`) used by every script; orchestrates deploy, verify, scan and triage; chosen over a heavier tool because the POC is glue between CLIs; readable automation a student can follow line by line, needing only the CLIs listed under Tools you need. |
| 🌿 **Git** | Distributed version control; the workflow builds a throwaway repo with `development` and five `feature/*` branches (four security branches plus `feature/overwrite-pitfall`) and merges them; chosen because branch-per-project-key is exactly what the POC tests; reproducible branch history on every run without touching this repository. |
| 🪪 **GKE Workload Identity** | Maps Kubernetes service accounts to Google service accounts (`--workload-pool`, `GKE_METADATA`); hides the node's metadata server from pods; chosen over node-wide service-account keys because pods need no Google credentials here; no static keys and no metadata-server credential leakage. |
| 🧱 **Docker Buildx** | BuildKit-based `docker build` front end (`docker buildx build --platform linux/amd64`); builds the four app images; chosen so images built on any workstation run on amd64 GKE nodes; reproducible single-platform images with no provenance noise. |
| 🔎 **Elasticsearch (embedded in SonarQube)** | Search engine bundled inside the SonarQube pod that indexes issues and components; powers the UI and API search; not chosen separately, it ships with SonarQube; it is why the chart needs the privileged `init-sysctl` (`vm.max_map_count`) and a 1 GB search heap. |
| ✏️ **draw.io (diagrams.net)** | Free diagram editor whose `.drawio` source exports to SVG/PNG; draws `docs/architecture.svg`; chosen because the source file is versionable text next to the code; the diagram can be edited and re-exported by anyone. |

---

## 🗂️ Repository Layout

```text
sonarqube/
├── POC-RESULTS.md               # Findings: native-branch rejection, workaround, rule coverage, recipe
├── docs/architecture.svg        # Architecture diagram (rendered from docs/architecture.drawio)
├── infra/
│   └── create-cluster.sh        # Idempotent GKE cluster (3 x e2-standard-2, Dataplane V2) + Artifact Registry
├── helm/
│   ├── postgres.yaml            # PostgreSQL 16 StatefulSet + PVC in `sonarqube` namespace
│   └── values-community.yaml    # Official SonarSource Helm chart values (`community.enabled=true`)
├── k8s/
│   ├── namespaces.yaml          # `sonarqube` and `sample-apps` (PSS restricted) namespaces
│   ├── network-policies.yaml    # Dataplane V2 NetworkPolicies isolating PostgreSQL & sample apps
│   └── apps/                    # Kubernetes Deployments & Services for the 4 sample microservices
├── apps/
│   ├── java-app/                # Java 21 Maven microservice
│   ├── nestjs-app/              # NestJS TypeScript microservice
│   ├── python-app/              # Python 3.12 Flask microservice
│   └── go-app/                  # Go 1.23 net/http microservice
└── scripts/
    ├── build-push-apps.sh       # Build (multi-stage for Java/NestJS/Go) & push to GCP Artifact Registry
    ├── deploy-all.sh            # Full idempotent deploy (GKE + images + PostgreSQL + SonarQube + apps)
    ├── scan-app.sh              # Run SonarScanner via Docker against an app directory
    ├── triage-baseline.sh       # Accept the two known Python findings so the baseline gate is green
    ├── poc-branch-workflow.sh   # End-to-end Git multi-branch -> QA -> fix -> merge -> development POC
    ├── verify.sh                # Verify GKE nodes, pods, sample app /health endpoints, and SonarQube API
    └── teardown.sh              # Delete GKE cluster and Artifact Registry repository
```

---

## 🧰 Tools you need

- `gcloud` (authenticated, with a project that can create GKE and Artifact Registry)
- `kubectl` and `helm` 3
- `docker` with Buildx (builds and runs the scanner/Maven containers)
- `bash` 4+, `curl`, `python3`, `git`, `openssl`

## 🚀 Quick Start

```bash
cd sonarqube
./scripts/deploy-all.sh
./scripts/verify.sh
./scripts/triage-baseline.sh      # green Python baseline (idempotent; no-op before the first scan)
./scripts/poc-branch-workflow.sh  # runs triage-baseline.sh itself, so no manual step is needed
```

> The scripts default to `CLUSTER_NAME=sonarqube-poc` and `AR_REPO=sonarqube-apps`. The measured POC run used the
> earlier names `sonarcube-poc` / `sonarcube-apps`; override `CLUSTER_NAME` and `AR_REPO` if your resources use
> other names. `infra/create-cluster.sh` derives the master-authorised network from `ifconfig.me`; set
> `AUTHORIZED_NETWORKS=<cidr>` to skip that call. `./scripts/deploy-all.sh --check-credentials` validates the
> stored admin password and scanner token without changing anything.

### ✅ Prerequisites for a green run

`poc-branch-workflow.sh` sets a **strict default Quality Gate** (`bugs=0`, `vulnerabilities=0`,
`hotspots reviewed=100%` — exactly these 3 overall-code conditions). The 4 `new code` conditions SonarQube copies
into a new gate are removed on every run: branch projects are scanned once and have no new-code baseline, so
conditions such as `new_coverage` would fail clean branches.
Because the Python baseline legitimately trips two rules, the workflow calls `scripts/triage-baseline.sh`,
which marks them **False Positive** with a written justification — a fresh deploy therefore reaches the
green baseline with no manual step. Run that script yourself only if you scan the Python baseline outside
the workflow.

| Project | Rule | Transition used |
|---|---|---|
| `python-app-development` | `python:S4502` (CSRF) | False Positive — stateless JSON API, no session/form |
| `python-app-development` | `python:S8392` (bind `0.0.0.0`) | False Positive — required in-container; ClusterIP only, no Ingress |

Every scan in the workflow goes through `run_scan_soft`; the only exception is the native-branch test,
which must capture a validation rejection. `run_scan_soft` records the gate result and continues, so one
log can show a red gate next to a green one. A failing scan is distinguished by the **gate status, not the
exit code** — only a real `QUALITY GATE STATUS: FAILED` is a soft success, while auth, network, Docker,
Maven and validation errors are printed in full and abort the run with their exit code.

---

## 🔐 Security posture

- `sample-apps` enforces PSS **`restricted`**: non-root, seccomp `RuntimeDefault`, no privilege escalation,
  all capabilities dropped, `readOnlyRootFilesystem: true` with an `emptyDir` on `/tmp` where the runtime
  needs scratch space.
- The `sonarqube` namespace is **not** `restricted`: the official chart's `init-sysctl` container is
  privileged because SonarQube's embedded Elasticsearch requires `vm.max_map_count` on the node, and the
  chart-managed containers need to write to their data volume. That is a property of the chart, not a
  relaxation introduced here. NetworkPolicies restrict ingress to SonarQube and PostgreSQL, but egress is
  restricted only for `sample-apps` (cluster DNS plus same-namespace peers); egress from the SonarQube and
  PostgreSQL pods is **not** restricted in this POC.
- PostgreSQL runs as uid 70 with no privilege escalation, all capabilities dropped and
  `seccompProfile: RuntimeDefault`, and is reachable only from the SonarQube pod.
- The 4 sample-app images and the PostgreSQL image are pinned by digest; the SonarQube image is pinned by
  the chart to its exact version tag `26.12.0.136340` (`community.buildNumber`) — the chart exposes
  `image.repository`/`image.tag` only, no digest field, and putting `@sha256:…` into `image.tag` is rejected
  by the API server because the chart copies the tag into the `app.kubernetes.io/version` label.
- Credentials and the scanner token are generated locally into `~/.config/sonarqube-poc/sonarqube.env`
  (mode `600`, git-ignored) and are never committed to Git.
