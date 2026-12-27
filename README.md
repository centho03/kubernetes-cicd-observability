# Kubernetes CI/CD, Observability & Security

Migration of the **Infrastructure Insight** application (FastAPI backend + React/nginx frontend), Jenkins CI/CD pipeline, and full observability stack (Prometheus, Alertmanager, Grafana, and EFK) from VirtualBox VMs to a hardened, reproducible local **Minikube** Kubernetes cluster.

## Architecture Overview

```text
                        http://*.k8s-observability.test (port 80)
                                        │
                                        ▼
                         [ ingress-nginx (Ingress) ]
         ┌──────────────┬───────────────┼───────────────┬──────────────┐
         ▼              ▼               ▼               ▼              ▼
   [ app ns ]      [ cicd ns ]   [ monitoring ns ]  [ logging ns ]  [ stress-tests ns ]
   restricted PSA  baseline PSA   privileged PSA     privileged PSA  privileged PSA
   ├─ frontend ×2  ├─ Jenkins     ├─ Prometheus      ├─ Kibana       └─ alert test pods
   │  (non-root    │  (static PV, │  (Operator +     ├─ ES master+data
   │   uid 101)    │   JCasC,     │   ServiceMon)    │  (StatefulSets)
   └─ backend ×1   │   RBAC)      ├─ Alertmanager ──► Discord webhooks
      (non-root    └─ Agent pods  └─ Grafana (3 DBs) ├─ Fluent Bit (DS)
       uid 1000)      (Kaniko)                       └─ ES Exporter
                         │
                         ▼
               [ kube-system: registry ]
```

For deeper design details, see:
- [docs/architecture.md](docs/architecture.md) — cluster layout, networking, storage, security, and CI/CD flow
- [docs/alerting.md](docs/alerting.md) — alert rules, Alertmanager routing/inhibition, and the review-safe test runbook
- [docs/lessons-learned.md](docs/lessons-learned.md) — VM-to-Kubernetes trade-offs, Minikube limits, and pitfalls solved

---

## Requirements

- **OS:** Linux with hardware virtualization (KVM + `libvirtd`)
  - Packages: `qemu-system-x86`, `libvirt-daemon-system`, `libvirt-clients` (user added to `libvirt` and `kvm` groups)
  - **Fallback driver:** VirtualBox (`--driver=virtualbox`), though KVM is strongly recommended for lower RAM overhead during screen sharing. Do not run KVM and VirtualBox VMs simultaneously.
- **VM allocation:** 6 vCPUs, 9 GB RAM (`9216 MB`), 40 GB sparse disk
- **CLI tools:** `minikube`, `kubectl`, `helm`, `k9s` (recommended terminal viewer, ~50 MB RAM)

### Pinned Versions

Jenkins and Helm chart versions used by `scripts/up.sh` are pinned in [scripts/versions.env](scripts/versions.env); Elasticsearch, Kibana, and app images are pinned in their manifests/Dockerfiles:

| Component | Version | Notes |
|---|---|---|
| `minikube` | `v1.39.0` | `kvm2` driver, Calico CNI |
| `kubectl` (client) | `v1.37.4` | |
| `jenkins/jenkins` | `2.541.3-lts-jdk21` | Custom CI/CD image (`cicd/jenkins/Dockerfile`) |
| `elasticsearch` & `kibana` | `8.19.26` | Plain YAML StatefulSets + Deployment in `logging` |
| `prometheus-community/kube-prometheus-stack` | `96.3.0` (app `v0.95.2`) | Installed in `monitoring` |
| `fluent/fluent-bit` | `0.59.0` (app `5.2.1`) | Installed in `logging` |
| `prometheus-community/prometheus-elasticsearch-exporter` | `8.3.0` (app `v1.11.0`) | Installed in `logging` |

---

## Setup (Rebuild from Nothing)

### Before you run `up.sh`
If cluster secrets are not yet created, `up.sh` runs `scripts/create-secrets.sh`, which prompts interactively for 4 secrets (values are hidden and never stored in Git):
- **Jenkins admin password** (`cicd/jenkins-admin`)
- **Git username & read-only access token** (`cicd/git-credentials`) for Jenkins SCM polling
- **Grafana admin username** (default `admin`) **& password** (`monitoring/grafana-admin`)
- **Discord webhook URL** for warnings + optional separate critical webhook URL (`monitoring/alertmanager-discord`)

1. **Clone the repository and run the bring-up script:**
   ```bash
   ./scripts/up.sh
   ```
   `up.sh` checks version consistency, starts Minikube (`kvm2` + Calico), enables `ingress`, `registry`, and `metrics-server`, creates namespaces, prompts for secrets via `scripts/create-secrets.sh` if missing, builds/pushes images, installs pinned Helm charts, applies all manifests and security policies, waits for readiness, and imports Kibana dashboards.

2. **Add the `/etc/hosts` entry** printed at the end of `up.sh`:
   ```text
   <minikube-ip> app.k8s-observability.test grafana.k8s-observability.test prometheus.k8s-observability.test alertmanager.k8s-observability.test kibana.k8s-observability.test jenkins.k8s-observability.test
   ```

3. **Secret management & rotation:**
   - Secrets are never stored in Git. They are created interactively by `./scripts/create-secrets.sh` (`jenkins-admin`, `git-credentials`, `grafana-admin`, `alertmanager-discord`).
   - To rotate any secret, re-run `./scripts/create-secrets.sh` and restart the affected Deployment (e.g., `kubectl -n monitoring rollout restart deploy/kps-grafana`).

---

## Usage

### Service URLs & Logins

| Service | URL | Auth / Secret Name |
|---|---|---|
| **Infrastructure Insight app** | `http://app.k8s-observability.test` | Public (lab) |
| **Jenkins CI/CD** | `http://jenkins.k8s-observability.test` | User `admin` / Secret `cicd/jenkins-admin` (`password`) |
| **Grafana** | `http://grafana.k8s-observability.test` | Secret `monitoring/grafana-admin` (`admin-user`, `admin-password`) |
| **Prometheus** | `http://prometheus.k8s-observability.test` | None (lab-only, local VM network) |
| **Alertmanager** | `http://alertmanager.k8s-observability.test` | None (lab-only, local VM network); Discord URL in `monitoring/alertmanager-discord` |
| **Kibana** | `http://kibana.k8s-observability.test` | None (lab-only, local VM network) |

### CI/CD Pipeline & Rollback
- Jenkins polls the Git repository every 2 minutes and runs `cicd/Jenkinsfile` in a throwaway Kubernetes agent pod (`Checkout -> Quality -> Build & Push (Kaniko) -> Scan (Trivy) -> Deploy -> Smoke`). The Scan stage logs HIGH and CRITICAL findings and stops the pipeline before Deploy on any CRITICAL finding not accepted in `.trivyignore`.
- **Rollback demo:** Trigger the job with parameter `BREAK_DEPLOY=true` to deploy a non-existent tag; `maxUnavailable: 0` keeps existing pods serving while the `post { failure }` stage automatically runs `kubectl -n app rollout undo`.

### Alerting & Stress Tests
All 9 required alerts (plus `FluentBitNoContainerLogs`) are defined in `manifests/monitoring/alerts/cluster-alerts.yaml` and routed to Discord via Alertmanager with grouping (`[alertname, namespace]`), throttling, and critical-over-warning inhibition.
See [docs/alerting.md](docs/alerting.md) for the full test runbook (all stress loads run inside the Minikube VM in the `stress-tests` namespace).

---

## Security & Lab Limitations

- **Pod Security Admission (PSA):** `app` enforces `restricted` (both `backend` `uid=1000` and `frontend` `uid=101` run non-root with dropped capabilities); `cicd` enforces `baseline` (required for Jenkins' `fix-permissions` init container and Kaniko); `monitoring`, `logging`, and `stress-tests` use `privileged`.
- **Network Segmentation:** Default-deny ingress Calico `NetworkPolicy` in both `app` and `logging` (restricting Elasticsearch `:9200` strictly to `logging` pods, `:9300` to ES nodes, Kibana `:5601` to `ingress-nginx`, and metrics ports to `monitoring`).
- **Resource Governance:** `LimitRange` and `ResourceQuota` enforced in `app` and `cicd` (`cicd` sized for peak agent-pod limits).
- **Lab-only simplifications:** Prometheus, Alertmanager, Kibana, and Elasticsearch run without authentication because the cluster is reachable only from the local host on Minikube's private libvirt network (`mk-minikube`). `kubeEtcd` and `kubeProxy` scraping are disabled because Minikube binds them to `127.0.0.1`. `ingress-nginx` is used via the Minikube addon (in production, use a maintained controller such as Traefik or Gateway API).

---

## Additional Features

Beyond the core requirements, this setup includes:
- **Pod Security Admission (PSA):** `restricted` enforced on `app` (non-root containers, read-only rootfs on backend, dropped capabilities, `automountServiceAccountToken: false`) and `baseline` (with `warn: restricted`) on `cicd`.
- **Resource Governance:** `LimitRange` and `ResourceQuota` enforced in `app` and `cicd`, plus `Guaranteed` QoS (equal CPU/memory requests and limits) on Elasticsearch StatefulSets so stress tests evict `BestEffort` pods before logging storage.
- **Defense-in-Depth Network Segmentation:** Default-deny ingress Calico `NetworkPolicy` in both `app` and `logging` (explicitly isolating Elasticsearch `:9200`/`:9300`, Kibana `:5601`, and Prometheus scrape ports).
- **Daemonless CI/CD (Kaniko, no privileged mode) with Automatic Rollback:** Jenkins runs ephemeral Kubernetes agent pods using Kaniko (no Docker-in-Docker or privileged mode), least-privilege RBAC (`jenkins` vs. `jenkins-deployer`), a smoke-test stage verifying load balancing across both frontend replicas, and automatic `kubectl rollout undo` on failure (demonstrable via the `BREAK_DEPLOY=true` job parameter).
- **Image Scanning Before Deploy (Trivy):** a `Scan` stage runs `aquasec/trivy:0.77.0` in the agent pod against the exact SHA-tagged images in the in-cluster registry. HIGH and CRITICAL findings are logged; unaccepted CRITICAL findings fail the build so Deploy never starts. Accepted CVEs are documented in `.trivyignore`.
- **Frontend Autoscaling (HPA):** `manifests/autoscaling/frontend-hpa.yaml` scales the frontend between 2 and 5 replicas at 50% CPU of its request (`autoscaling/v2`, 60 s scale-down window), using the `metrics-server` addon. The Deployment keeps `replicas: 2`, so the app still starts with 2 frontend pods.
- **Silence-Aware Log Alerting:** Adds `FluentBitNoContainerLogs` alongside `FluentBitOutputErrors` so misconfigured log paths that produce silence instead of errors still fire an alert.
- **One-Command Reproducible Bring-Up:** `scripts/up.sh` pins Jenkins and Helm chart versions via `scripts/versions.env` (with Elasticsearch, Kibana, and app images pinned in manifests/Dockerfiles), verifies readiness, and automatically imports Kibana dashboards (`manifests/logging/kibana/dashboards.ndjson`).

---

## Repository Structure

```text
kubernetes-cicd-observability/
├── app/                      # FastAPI backend & React/nginx frontend (non-root, /metrics)
├── cicd/                     # Jenkinsfile & custom Jenkins Dockerfile + plugins.txt
├── docs/                     # architecture.md, alerting.md, lessons-learned.md, reviewer-notes.md
├── manifests/
│   ├── autoscaling/          # Frontend HorizontalPodAutoscaler (2–5 replicas)
│   ├── backend/              # Deployment, Service, ServiceMonitor
│   ├── cicd/                 # Jenkins RBAC, PVC, JCasC ConfigMap, Deployment, Service, Ingress
│   ├── frontend/             # ConfigMap, Deployment, Service, Ingress
│   ├── logging/              # Elasticsearch, Kibana, es-setup Job, Fluent Bit & ES exporter values, dashboards.ndjson
│   ├── monitoring/           # kube-prometheus-stack values, Grafana dashboard ConfigMaps, PrometheusRule alerts
│   ├── namespaces/           # Namespaces with Pod Security Admission labels
│   ├── security/             # NetworkPolicies, LimitRanges, ResourceQuotas
│   └── storage/              # Static PV for Jenkins
├── scripts/                  # versions.env, up.sh, down.sh, create-secrets.sh
├── tests/                    # stress-ng image & alert test manifests/scripts
└── .trivyignore              # Accepted CVEs for the pipeline's Trivy scan (empty)
```

---

## Cleanup

- **Pause (keep VM disk and all data):**
  ```bash
  ./scripts/down.sh
  ```
- **Full wipe (delete VM, disk, and all cluster state):**
  ```bash
  ./scripts/down.sh --delete
  ```
