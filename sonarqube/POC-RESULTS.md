# 🧪 POC Results — Can SonarQube Community Build (free) run a multi-branch QA workflow?

**Short answer: yes, it works — but not with native branches, and not equally well for every language.**

Free **SonarQube Community Build** refuses branch analysis outright. The workflow is still achievable by
treating **each branch as its own project** (`projectKey = <app>-<branch>`). That is what this POC
exercises end to end: separate feature branches get scanned, fail the Quality Gate, get fixed where a rule
actually fired, and merge into `development` — with `development` staying green and untouched in between.

Three constraints come with the free route, all measured below, and one of them (Go) is serious enough to
change an architecture decision.

---

## 🖥️ 1. Environment (what was actually deployed)

| Item | Value |
|---|---|
| Date | 2026-12-07 |
| GCP project | the project (`$PROJECT_ID`) |
| GKE cluster | `sonarcube-poc` (the run used the earlier name; renamed to `sonarqube-poc` in the repo since), zonal `us-central1-a`, GKE **1.36.4-gke.2377003** |
| Nodes | 3 × `e2-standard-2` (6 vCPU / 24 GB), Container-Optimized OS, Dataplane V2 |
| SonarQube | **Community Build `26.12.0.136340`** (`edition=community`, no licence) |
| Helm chart | `sonarqube/sonarqube` **2026.5.1008** — the latest release on the run date, official SonarSource repo |
| Quality gate | `POC-Strict-Overall`, set as default: **3 overall-code conditions** — `bugs > 0`, `vulnerabilities > 0`, `security_hotspots_reviewed < 100` (the 4 inherited `new code` conditions are removed: branch projects have no new-code baseline, so e.g. `new_coverage` failed clean branches) |
| Database | PostgreSQL 16 (StatefulSet + 10 Gi PVC, not the chart's bundled option) |
| Sample apps | java-app, nestjs-app, python-app, go-app — all in `sample-apps` ns, PSS `restricted` |
| Images | Artifact Registry `us-central1-docker.pkg.dev/…/sonarcube-apps/*` (the run used the earlier repository name; renamed to `sonarqube-apps` since), **digest-pinned** |

Deployment verification: `scripts/verify.sh` → **13/13 PASS**: GKE nodes Ready, PostgreSQL Running,
SonarQube pod Ready, 4/4 app deployments available, 4/4 app `/health`, SonarQube system `UP`, and
edition = `community`.

Cost control: everything runs within an 8 vCPU quota (3 nodes = 6 vCPU). No LoadBalancer, no
Ingress — SonarQube is reached over `kubectl port-forward` only, and the sample apps are `ClusterIP`.

---

## 🧪 2. Experiment 1 — native branch analysis is rejected, no free alternative found

Scanning with `-Dsonar.branch.name=feature/native-test` against the free edition:

```console
00:56:06.705 ERROR Validation of project failed:
  o To use the property "sonar.branch.name" and analyze branches, Developer Edition or above is required.
```

Scanner exit code **3**, analysis rejected before upload. The documented `sonar.branch.name` parameter is
refused outright; no alternative branch mechanism was found in the free edition. This records what was
tested — the rejection above — rather than an exhaustive search of every setting: branch analysis is
documented as a paid feature (Developer Edition and above).

> This is the single fact that decides the design. Everything below is the free workaround.

---

## 🌿 3. Experiment 2 — the free workaround: one project per branch

`projectKey = <app>-<branch>`, e.g. `python-app-feature-python-security`. A strict Quality Gate
(`POC-Strict-Overall`: bugs = 0, vulnerabilities = 0, hotspots reviewed = 100 % — **3 overall-code
conditions**) was set as default so a finding turns the gate red immediately. SonarQube copies 4 `new code`
conditions into every new gate; they are removed because a single-scan branch project has no new-code
baseline, so `new_coverage` alone would fail an otherwise clean branch.

### Baseline — `development`, all four apps

| Project key | Quality Gate | Open issues |
|---|---|---|
| `java-app-development` | ✅ OK | 0 |
| `nestjs-app-development` | ✅ OK | 0 |
| `python-app-development` | ✅ OK | 0 |
| `go-app-development` | ✅ OK | 0 |

(Two findings in the Python baseline — `S4502` CSRF and `S8392` bind-to-0.0.0.0 — were reviewed and marked
**False Positive** with a written justification, because the service is a stateless JSON API reachable
only via ClusterIP. That review is what makes the baseline green; `scripts/triage-baseline.sh` performs it
with equivalent justification comments, so a fresh deploy needs no manual step.)

### Feature branches — deliberately insecure code

| Branch | Injected flaw | Detected | Missed | Quality Gate |
|---|---|---|---|---|
| `feature/python-security` | MD5 hashing, `shell=True`, hardcoded password | `S4790` weak hash | `shell=True` command injection, hardcoded password | ❌ ERROR (2) |
| `feature/java-security` | SQL injection, MD5, hardcoded password, NPE | `S2077` SQLi, `S4790` weak hash | hardcoded password, NPE | ❌ ERROR (2) |
| `feature/nestjs-security` | `exec('echo ' + filter)`, hardcoded API key, `x == x` | only a code smell (`S6679`) | command injection, hardcoded key | ✅ OK (1 smell) |
| `feature/go-security` | MD5, `exec.Command("sh","-c", …+q)` on query input | **nothing** | everything injected | ✅ OK (0) |

The second Python finding, `S4502`, is the pre-existing CSRF rule from the baseline, not an injected flaw —
it is re-raised on every new project key. Of the three flaws injected into the Python branch, only the weak
hash was reported.

`development` re-checked immediately after the feature scans: **still 4 × OK, 0 issues** — projects are
fully isolated, so a failing feature branch never pollutes the mainline status.

### Fix commits, rescan, merge

| Branch | After fix | Merged into `development` |
|---|---|---|
| `feature/java-security` | ✅ OK (0) | ✅ |
| `feature/nestjs-security` | ✅ OK (0) | ✅ |
| `feature/go-security` | ✅ OK (0) | ✅ |
| `feature/python-security` | ❌ **ERROR (2)** | ✅ **merged despite a red gate** |
| `development` after all merges | ✅ 4 × OK | — |

The Python branch was merged **while its gate was still in ERROR**; it was not fixed. The two remaining
findings are `S4502` and `S8392` — the same two baseline rules already accepted on `python-app-development`,
only not on this project key. This is the operational tax described in finding 2: the branch gate is red
for a review decision, not for a code defect.

That branch project was triaged afterwards with the same two False-Positive transitions, so
`python-app-feature-python-security` now reports **QG=OK with 0 open issues** — the earlier ERROR line is
the state at merge time, not the current state.

Re-run on 2026-12-07 with the 3-condition gate: exit 0, `development` 4 × OK, and all four fixed branches
**OK (0)**, Python included (its project key had already been triaged, so the accepted findings stayed
False Positive). Before the inherited `new code` conditions were removed, `java-app-feature-java-security`
stayed ERROR after its fix only because of `new_coverage = 0 %`, not because of a finding.

---

## ⚠️ 4. Experiment 3 — the shared-key pitfall (why you must not reuse a key)

Scanning clean `development` and then a dirty feature branch into the **same** `python-app-shared-pitfall`
key:

```console
Shared key after scanning clean development:   QG=ERROR | open_issues=2
Shared key after scanning dirty feature branch: QG=ERROR | open_issues=1
```

The project does **not** lose its history: every analysis is kept, and a finding that no longer appears is
retained with the status **FIXED**. What a project cannot do is keep **per-branch status** — it has one gate
status, and that status always describes the most recent scan. Both scans in this demonstration reported
`QG=ERROR`, and that is the point: the gate cannot tell the two branches apart. The only thing that moved
was the open-issue count (2 → 1) as the second scan replaced the first one's findings; nothing records
which branch produced the status you are looking at. Reusing a project key across branches gives you a
current-looking status that silently belongs to a different branch — always give each branch its own key.

Note that the "clean `development`" scan used for this demonstration was itself failing the gate
(`QG=ERROR`, 2 open issues): the pitfall project never had the Python baseline findings triaged, which is
exactly the per-project triage gap described in finding 2.

---

## 📊 5. Findings

**1. Free edition has no branch analysis — the workaround is per-branch projects.**
Verified by the rejection of `sonar.branch.name`. `projectKey = <app>-<branch>` is the free route this POC
uses, and it supports the feature → fix → merge flow. This POC stored 19 analyses (plus 1 rejected native-branch attempt) across 4 languages and 6 branches
on the free Community Build, with no licence required.

**2. Per-branch projects are isolated — including your review decisions.**
A False Positive accepted on `python-app-development` does **not** apply to
`python-app-feature-python-security`. After the fix commit, that project still failed on `S8392` and
`S4502` — the same two findings already accepted on the mainline. Every new branch starts with a clean
slate, so **the same accepted findings must be re-triaged on every branch**. The POC performed that triage
manually; `scripts/triage-baseline.sh` now automates it, and it still has to run **per new branch project**,
because review decisions do not propagate. This is the main operational tax of the free workaround: not
money, but recurring review.

**3. Language coverage is very uneven — Go has zero security rules (tested build: SonarQube Community Build 26.12.0.136340).**
Rule inventory on the live server, by language:

| Language | Vulnerability rules | Security hotspot rules | Bug rules | Code smell rules |
|---|---|---|---|---|
| Java | 63 | 0 | 204 | 513 |
| Python | 62 | 0 | 130 | 269 |
| TypeScript | 69 | 0 | 103 | 381 |
| **Go** | **0** | **0** | 7 | 30 |

There are **0 security hotspot rules** on this server for these languages, so the gate's
`security_hotspots_reviewed < 100` condition cannot fail here; it is kept so the gate stays correct on a
server that does ship hotspot rules.

A reachable command injection (`sh -c "echo " + user input`) and MD5 hashing in Go produced **no
findings at all**. Go has 37 rules in total on the tested server (SonarQube Community Build 26.12.0.136340),
none of them a vulnerability rule. For a Go service, that version of free SonarQube is a linter, not a security
scanner; re-check the rule count after an upgrade. Any security claim for Go needs a different
tool (gosec, Semgrep, Trivy/SCA) in the pipeline.

**4. The TypeScript shell-injection rule is deprecated and in no active profile.**
`typescript:S4721` ("OS commands should not be executed using a shell interpreter") does exist on this
server, but `/api/rules/show` reports its status as **DEPRECATED**, and it is in **no active quality
profile** — `actives=true` returns no profile for it. The measurable effect: the NestJS branch contained
`exec('echo ' + filter)` and the rule never fired; the whole TypeScript run produced one code smell
(`S6679`). Activating rules means creating a custom quality profile, which is a free feature but was not
exercised in this POC.

(Only rule keys confirmed with `/api/rules/show` are recommended here: `typescript:S2076` does not exist on
this server at all — HTTP 404 — so it is not a rule you can activate.)

**5. Community Build needs no licence for the core workflow.**
Verified in this POC: `edition=community`, and projects, analysis tokens, Quality Gates (a custom gate was
created and set as default), issue review and False-Positive acceptance all worked. No licence key was ever
entered. Licence state itself was inferred from the edition, not read from the API —
`/api/editions/is_valid_license` returns HTTP 404 on 26.12, so nothing here confirms a licence type, an
expiry or a billing model. What was not available is branch analysis and pull-request decoration.

---

## 🍳 6. Practical recipe if you adopt this

```bash
# per branch, in CI
export BRANCH="${CI_COMMIT_REF_NAME//\//-}"        # feature/x -> feature-x
sonar-scanner \
  -Dsonar.projectKey="myapp-${BRANCH}" \
  -Dsonar.qualitygate.wait=true
```

- One key per branch; delete stale branches' projects regularly or the project list becomes noise.
- Use **Overall code** gate conditions, not "new code" — a branch project has no baseline to diff against.
- Re-triage accepted findings per branch: `./scripts/triage-baseline.sh <project-key>` applies
  `/api/issues/do_transition` (`falsepositive`) plus an `/api/issues/add_comment` justification. Run it for
  every new branch project, not just the mainline.
- For Go, pair SonarQube with `gosec` / `Semgrep`; do not rely on Sonar for Go security.
- For TypeScript, create a custom quality profile and activate the security rules you need — check each key
  with `/api/rules/show` first: `typescript:S2077` exists, `typescript:S2076` does not exist (HTTP 404), and
  `typescript:S4721` exists but is **DEPRECATED** and in no active profile. No rule fired on the injected
  `exec('echo ' + filter)` code in this run, so cover it with another tool (e.g. Semgrep or an ESLint
  security plugin) rather than expecting a Sonar rule.

**Verdict (tested build: SonarQube Community Build 26.12.0.136340):** a multi-branch QA workflow on free
Community Build is possible and was demonstrated here. It costs per-branch re-triage and, on this build, it
does not cover Go security — but no licence was needed.

---

## 🔁 7. Reproduce / tear down

```bash
cd sonarqube
./infra/create-cluster.sh          # idempotent: cluster + Artifact Registry
./scripts/build-push-apps.sh       # 4 images -> Artifact Registry
./scripts/deploy-all.sh            # PostgreSQL + SonarQube chart + apps + credentials
./scripts/verify.sh                # 13 checks
./scripts/triage-baseline.sh       # green Python baseline (also called by the workflow)
./scripts/poc-branch-workflow.sh   # the 20-scan branch experiment
./scripts/teardown.sh              # delete cluster + registry
```

Credentials land in `~/.config/sonarqube-poc/sonarqube.env` (mode `600`, git-ignored).

> Node sizing note: across the runs, the node hosting SonarQube sat between ~76 % and ~86 % memory
> (the SonarQube pod used ~2.8 GB of its 4608 Mi (~4.5 GiB) limit). Fine for this workload; for real repositories give
> SonarQube its own node pool or a larger machine.
