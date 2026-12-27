# Kubernetes CI/CD & Observability plan

Move the Infrastructure Insight app (FastAPI backend and React/nginx frontend) and its tooling from VMs to a local Minikube cluster:

- **App:** 1 backend replica and 2 frontend replicas, Services, Ingress and NetworkPolicies
- **Storage:** a static PV/PVC pair (Jenkins) and dynamic PVCs (Elasticsearch, Prometheus, Grafana, Alertmanager)
- **CI/CD:** Jenkins inside the cluster. It builds images with Kaniko, pushes them to the in-cluster registry and deploys with `kubectl`.
- **Observability:** kube-prometheus-stack (Prometheus, Alertmanager, Grafana) and EFK (Elasticsearch, Fluent Bit, Kibana). Alerts go to Discord.

**Rule:** do the mandatory phases (0–9) in order. The **[Extra]** phase 10 (Trivy, HPA) and the **[Bonus]** phase 11 (Sealed Secrets) only add Quality points and never block the review.

> **Current state (after Phase 10):**
> - **Completed:** Phases 0, 1, 2, 3, 4, 5, 6, 7, 8, and 10 (`[Extra]`).
> - **Running:** Freshly rebuilt Minikube cluster (`kvm2`, Calico CNI, `ingress`, `registry`, `metrics-server`) verified from scratch via `./scripts/down.sh --delete && ./scripts/up.sh`: `app` namespace (`backend` ×1, `frontend` ×2, Services, Ingress `app.k8s-observability.test`, NetworkPolicies, `LimitRange` + `ResourceQuota`, `ServiceMonitor` `backend`); static PV `jenkins-pv` (`5Gi`, `RWO`, `Retain`, `manual`, `/data/jenkins-home`) Bound to `cicd/jenkins-pvc`; `cicd` namespace (Jenkins `2.541.3-lts-jdk21`, JCasC ConfigMap, RBAC `jenkins` + `jenkins-deployer`, Service, Ingress `jenkins.k8s-observability.test`, `LimitRange` + `ResourceQuota` `8Gi`/`7` CPU); `monitoring` namespace (`kps` Helm release `kube-prometheus-stack-96.3.0`, Prometheus `5Gi` PVC, Grafana `1Gi` PVC, Alertmanager `1Gi` PVC with `alertmanager-discord` mounted as volume + Discord default/critical receivers + grouping/throttling/inhibition, Operator, `kube-state-metrics`, `node-exporter`, Ingresses `prometheus.k8s-observability.test`, `grafana.k8s-observability.test`, `alertmanager.k8s-observability.test`, 3 dashboard ConfigMaps, `PrometheusRule` `cluster-alerts` with 9+1 alerts); `logging` namespace (`es-master-0` + `es-data-0` StatefulSets `8.19.26` green with 2× `5Gi` PVCs and `Guaranteed` QoS, `es-setup` Job with ILM `logs-7d` + `logs-template`, Kibana `8.19.26` + Ingress `kibana.k8s-observability.test` + 3 dashboards auto-imported by `up.sh`, Fluent Bit Helm release `fluent/fluent-bit` `0.59.0` DaemonSet + `ServiceMonitor`, `es-exporter` Helm release `prometheus-elasticsearch-exporter` `8.3.0` + `ServiceMonitor`, `logging` default-deny + allow NetworkPolicies); `stress-ng:local` image loaded in Minikube and alert test files in `tests/alerts/`; Secrets in `cicd` (`jenkins-admin`, `git-credentials`) and `monitoring` (`grafana-admin`, `alertmanager-discord`).
> - **Changes from original plan:** Phase 5: `kube-prometheus-stack` pinned to `96.3.0` / `v0.95.2`. Phase 6: Minikube stores systemd journals in `/run/log/journal` (not `/var/log/journal`), so `fluent-bit-values.yaml` adds a read-only hostPath mount for `/run/log/journal`; `fluent/fluent-bit` pinned to `0.59.0`, `prometheus-elasticsearch-exporter` pinned to `8.3.0`; Elasticsearch pods set equal CPU (`500m`) and memory (`896Mi`, later raised to `1152Mi`) requests/limits for true `Guaranteed` QoS. Phase 7: added `tests/alerts/fluent-bit-wrong-path-values.yaml` alongside `fluent-bit-broken-values.yaml` to test `FluentBitNoContainerLogs` cleanly; stress pod files named `node-cpu-stress.yaml`, `node-memory-stress.yaml`, and `container-memory-stress.yaml`. Phase 8: `cicd` ResourceQuota set to `limits.memory: 8Gi` / `limits.cpu: "7"` (above the 7Gi/6 minimum for Phase 10 Trivy headroom); `logging` NetworkPolicy also explicitly allows TCP `9300` between Elasticsearch pods for cluster transport; `scripts/up.sh` installs `kube-prometheus-stack` before applying `manifests/backend/` and `manifests/monitoring/alerts/` so CRDs exist on a clean rebuild, and imports Kibana dashboards via `curl --resolve` through `ingress-nginx`.
> - **Unfinished / Next:** Phase 9 (Review rehearsal). Phase 10 (`[Extra]` Trivy `0.77.0` + HPA) is done: the HPA load test passed (2 → 5 → 2), and Jenkins build #6 ran Checkout → Quality → Build & Push → Scan → Deploy → Smoke green (Scan ~11 s, 0 CRITICAL in both images). Optional: Phase 11 (`[Bonus]` Sealed Secrets).
> - **Known issues:** None (`kubeEtcd` and `kubeProxy` disabled as planned since they bind to `127.0.0.1` in Minikube; Elasticsearch `xpack.security.enabled: false` is lab-only and restricted by NetworkPolicy in `logging`).

---

## 1. What the existing app gives us

Read from the previous VM project (read-only, nothing copied from `secrets.yml` or `keys/`).

| Item | Backend | Frontend |
|---|---|---|
| Language | Python 3.12, FastAPI, uvicorn | TypeScript/React (Vite), served by nginx 1.28 (Alpine) |
| Dockerfile | `backend/Dockerfile`, base `python:3.12.16-slim` | `frontend/Dockerfile`: two stages, `node:24.23.0-alpine` then `nginx:1.28.3-alpine` |
| Container port | **8080** | **80** → changed to **8080** in Phase 0, so nginx can run as non-root |
| Runs as | `appuser` (non-root, UID 1000 expected; check with `id` in the pod) | root nginx master process → changed to the `nginx` user in Phase 0 |
| Endpoints | `/health`, `/metrics` (JSON), `/prometheus` (Prometheus text) | `/` (static site), `/metrics` proxied to the backend |
| Tests | `backend/tests/test_health.py` calls `/health`, `/metrics` and `/prometheus` | ESLint only |
| Environment variables | `APP_VERSION` (shown on the page) | `BACKEND_HOST` (host:port of the backend), `WEB_SERVER_NAME` (sent as the `X-Responding-Web-Server` header) |
| Logs | One JSON line per request on stdout | nginx access log on stdout |
| Old image names | `192.168.56.15:5000/backend:<sha>` | `192.168.56.15:5000/frontend:<sha>` |

### `/metrics` check: it returns JSON, so it gets converted

What the app does today:

- `/metrics` returns **JSON**. The frontend polls it every 5 s to draw the page.
- `/prometheus` returns **Prometheus text format** (`prometheus_client.generate_latest`), with:
  - `http_requests_total{method,path,status}`
  - `http_request_duration_seconds` (a histogram)
  - `app_metrics_served_total{responding_web_server}`: the custom metric

**Decision:** swap the paths (Phase 0.5), so `/metrics` means what Kubernetes tools and reviewers expect:

| Path after the change | Returns | Used by |
|---|---|---|
| `/metrics` | Prometheus text | Prometheus (ServiceMonitor default path) |
| `/api/metrics` | JSON | the React page, through the frontend nginx |

- nginx proxies only `/api/metrics`, so the Prometheus metrics stay internal to the cluster.
- **Bonus effect:** in Kubernetes, `WEB_SERVER_NAME` becomes the frontend **pod name**. The custom metric and the web page then show which of the two frontend pods answered, which proves load balancing.

The old registry (`192.168.56.15:5000`) lived on the `cicd` VM. It is replaced by Minikube's `registry` addon.

---

## 2. Key decisions

| Decision | Choice | Why |
|---|---|---|
| Minikube driver | **`kvm2`** (VirtualBox as fallback) | See below |
| Network plugin (CNI) | `--cni=calico` | Minikube's default network plugin ignores NetworkPolicies, and Calico enforces them. It must be chosen at `minikube start`. |
| Container runtime | `docker` (inside the VM) | `minikube image build` and `docker push` work inside the node |
| Registry | Minikube `registry` addon | In-cluster, free, needs no account. Images keep coming "from a container registry". |
| Ingress | Minikube `ingress` addon (ingress-nginx) | One command, and reachable at `minikube ip` on port 80 with a VM driver, so no `minikube tunnel` is needed. **Known limit:** Kubernetes retired ingress-nginx (announced November 2025, maintenance ended March 2026), so it gets no more security fixes. Acceptable for a laptop-only lab. A maintained drop-in is **Traefik** (Helm chart), which reads the same `Ingress` resources. Gateway API is the long-term successor, but it uses different resources than the task's "Ingress resource". |
| Cluster viewer | **k9s** (terminal, ~50 MB RAM) during the review; Freelens optional while building | Freelens is an Electron app and uses roughly 0.5–1 GB of RAM, which competes with Discord. The task calls a Lens-like app "beneficial", not required. |
| Hostnames | `*.k8s-observability.test` in `/etc/hosts` | `.test` is reserved for testing. `.local` can clash with mDNS on Ubuntu. |
| App manifests | Plain YAML | You must explain every line |
| Monitoring | Helm chart `kube-prometheus-stack` with a values file in git | Too big to write by hand. The Prometheus **Operator** answers the Operators question. |
| Logging | Elasticsearch and Kibana as plain YAML (2 StatefulSets). Fluent Bit and the Elasticsearch exporter from Helm charts. | Writing StatefulSets yourself teaches Deployment vs StatefulSet. Fluent Bit's chart handles node mounts and RBAC. |
| Elasticsearch layout | `es-master` (1 pod: master and data) and `es-data` (1 pod: data only), index replicas = 1 | Stopping `es-data` gives a clean **yellow** without losing the master, the same design as the previous VM lab |
| CI/CD | Jenkins (custom image with plugins, Configuration as Code), **written as plain manifests** | You already know Jenkins. Writing the ServiceAccount, Role and RoleBinding yourself is what the review asks about. |
| Image builds in the pipeline | Kaniko, **one container per image** (`kaniko-backend`, `kaniko-frontend`) in the agent pod, no `--cleanup` | Builds without a Docker daemon or a privileged pod, and is allowed by the `baseline` Pod Security level of `cicd`. Kaniko builds by changing its own container's filesystem, so each image gets a fresh container. (`--cleanup` would also wipe Kaniko's working directory `/workspace`, and the next `sh` step in that container would fail to start.) Google archived Kaniko in 2025: pin the last release (`v1.23.2-debug`), or use Chainguard's fork. Rejected alternative: rootless BuildKit needs `seccomp` and `AppArmor` set to `Unconfined`, which `baseline` forbids. |
| Pod Security | `app`: `restricted` (both app containers non-root). `cicd`: `baseline`. `monitoring`, `logging`, `stress-tests`: `privileged` | Set when the namespaces are created (Phase 2.1), so every manifest is checked from the first `apply` |
| Pipeline trigger | SCM polling every 2 min | Your Git host cannot reach a webhook on a laptop-only cluster |
| Alerting | Prometheus rules (`PrometheusRule`) and Alertmanager, with a Discord receiver | The task says "Prometheus and Alertmanager" (not Grafana alerting as last time) |
| Secrets | Created by `scripts/create-secrets.sh` (asks for values), never written to git | Meets "no plain-text secrets in manifests" |

### Driver choice: KVM (a VM driver), not docker

| Driver | Node disk (`df`) | Node memory and CPU seen by node_exporter | Stress test risk to your laptop |
|---|---|---|---|
| `docker` | **Your real 246 GB partition** | **Your laptop's `/proc`**: the memory alert means filling *laptop* RAM | High: the disk test would need about 50 GB, and the memory test would starve Discord |
| **`kvm2`** | Its own 40 GB sparse `qcow2` disk | The VM's 9 GB and 6 vCPUs only | **Lowest:** capped at the VM's size, and the laptop can swap out idle VM memory when it runs short |
| `virtualbox` | Its own 40 GB virtual disk | The VM's 9 GB and 6 vCPUs only | Low, but memory the guest has touched stays locked, so under pressure the laptop can only squeeze Discord and the browser |

**Recommendation: `kvm2`.** KVM is built into the Linux kernel (`kvm_amd` is already loaded on this laptop). The VM's memory is ordinary Linux process memory, so the kernel can reclaim idle pages if the laptop runs short during the screen share. That fits the main goal of keeping Discord smooth.

- **Cost:** installing libvirt and QEMU once (Phase 0.2, about 15 minutes).
- **Fallback:** VirtualBox is already installed and proven by the previous lab VMs. If kvm2 gives trouble, use `--driver=virtualbox`; the disk mount then becomes `/mnt/sda1` and the IP range `192.168.59.x`.
- **Never run KVM and VirtualBox VMs at the same time:** both want the CPU's virtualization feature (AMD-V). Run `minikube stop` before starting the previous lab VMs again.

---

## 3. Architecture

```
 Laptop browser ──► /etc/hosts *.k8s-observability.test ──► <minikube ip>:80
                                                        │
 ┌──────────────────────────── Minikube VM (kvm2, 6 vCPU, 9 GB, 40 GB) ──────────────────────────┐
 │ ingress-nginx ──┬─► app: frontend Service ─► frontend ×2 (:8080) ─► backend Service ─► backend │
 │                 ├─► monitoring: Grafana, Prometheus, Alertmanager ──► Discord webhook          │
 │                 ├─► logging: Kibana                                                            │
 │                 └─► cicd: Jenkins                                                              │
 │                                                                                                │
 │ Metrics (pulled): Prometheus ◄─ ServiceMonitors ─ kubelet/cAdvisor, node-exporter,             │
 │                   kube-state-metrics, apiserver, backend /metrics, es-exporter, fluent-bit     │
 │ Logs (pushed):    Fluent Bit (DaemonSet) ─► Elasticsearch (es-master + es-data) ─► Kibana      │
 │ CI/CD:            Jenkins ─► agent pod (python, node, 2× kaniko, kubectl) ─► registry addon    │
 │                            └─ ServiceAccount jenkins-deployer ─► kubectl set image -n app      │
 │ Storage:          static PV (Jenkins, hostPath /data) + StorageClass "standard" (dynamic PVCs) │
 └────────────────────────────────────────────────────────────────────────────────────────────────┘
```

**Namespaces:** `app`, `cicd`, `monitoring`, `logging`, and `stress-tests` (alert tests only). Minikube adds `kube-system` and `ingress-nginx`.

---

## 4. Sizing: will it fit?

### Minikube size

| Setting | Value | Reasoning |
|---|---|---|
| `--cpus` | **6** (of 16 threads) | A CPU stress test can use at most 6 threads, so the laptop keeps **10 threads** for Discord, the browser and the desktop |
| `--memory` | **9216 MB** | The stack needs about 6.0 GB at rest and about 7.5 GB during a build. The laptop keeps about 5.5 GB, compared with about 4 GB at the last review (VMs used about 11 GB). |
| `--disk-size` | **40g** | Images take about 8–10 GB and PVCs about 20 GB at most. The `qcow2` disk file grows on demand, and `fallocate` doesn't write data, so the disk test barely uses laptop disk (85 GB free). |

### Memory budget inside the VM (estimates; measure with `kubectl top pods -A`)

| Component | Limit | Typical use |
|---|---|---|
| Kubernetes system (apiserver, etcd, scheduler, controller manager, CoreDNS, kube-proxy, kubelet, Docker) | none | ~900 MB |
| Calico, ingress-nginx, registry, metrics-server | addon defaults | ~350 MB |
| App: backend 256 Mi, frontend 2 × 128 Mi | 512 Mi | ~200 MB |
| Jenkins controller (`-Xmx768m`) | 1.5 Gi | ~1.0 GB |
| Jenkins agent pod (**only during a build**: python, node, 2 × kaniko, kubectl; one Kaniko works at a time) | ~4.5 Gi total | **+1.5 GB peak** |
| Prometheus 1 Gi, Grafana 256 Mi, Alertmanager 128 Mi, operator, kube-state-metrics, node-exporter | ~1.7 Gi | ~1.1 GB |
| es-master and es-data (heap 384 MB each, as in the previous VM lab; machine learning off) | 2 × 1152 Mi (raised from 896 Mi after `es-master-0` was OOMKilled) | ~1.7 GB |
| Kibana | 1 Gi | ~700 MB |
| Fluent Bit, Elasticsearch exporter | 192 Mi | ~80 MB |
| **Total at rest / during a build** | | **~6.0 GB / ~7.5 GB of 9 GB** |

**Verdict: the full stack fits at once**, with three rules:

1. **Never run a Jenkins build during the node memory test.** Do the CI/CD demo first, then the alert tests.
2. **Only `--memory` protects the laptop.** The laptop sees the VM as one block of up to 9 GB, whatever runs inside it. The memory stress test fills the VM to about 93% either way, so budget the laptop as if the **whole 9 GB** is used. The guest doesn't hand freed memory back on its own, and KVM only lets the laptop swap idle VM pages under pressure: a safety net, not free memory.
3. **Inside the VM**, `kubectl -n cicd scale deploy jenkins --replicas=0` frees about 1 GB after the CI/CD demo (its data stays on the PV). That helps the *cluster* if pods are short of memory, but does **not** give the laptop anything back.
4. **Decide the final size from measurement** (Phase 9.3): keep 9216 MB while building. If the dry run shows the laptop too tight, recreate Minikube with `--memory=8704`.

### Laptop rules for the review (screen sharing headroom)

- Power off the previous lab VMs (`vagrant halt` in that folder; they keep their data). They used about 11 GB, and VirtualBox VMs cannot run alongside a KVM VM anyway.
- Before the call: `free -h` should show **4 GB or more available** with Minikube running. Close what you don't need: extra browser windows, extra VS Code windows, Docker Desktop containers.
- In Discord, share **one window** (the browser) at **720p / 15–30 fps**, not the whole screen at source resolution.
- Use **k9s**, not Freelens, as the cluster view during the call (saves about 0.5–1 GB of RAM).
- Keep `htop` open in a small terminal during the stress tests. Laptop CPU should stay below about 45% overall (6 of 16 threads).

---

## 5. Target folder structure

```
kubernetes-cicd-observability/
├── README.md
├── plan.md
├── app/                      # copied from the previous VM project (source only)
│   ├── backend/
│   └── frontend/
├── manifests/
│   ├── namespaces/           # namespaces.yaml (+ Pod Security labels)
│   ├── backend/              # deployment, service, configmap, servicemonitor
│   ├── frontend/             # deployment, service, configmap, ingress
│   ├── storage/              # static PV for Jenkins, test PVC
│   ├── cicd/                 # jenkins: rbac, pvc, deployment, service, ingress, casc configmap
│   ├── monitoring/           # kube-prometheus-stack values, alert rules, dashboards (ConfigMaps)
│   ├── logging/              # elasticsearch, kibana, fluent-bit values, es-exporter values, setup job, kibana ndjson
│   ├── security/             # networkpolicies, limitranges, resourcequotas, [Bonus] sealed/
│   └── autoscaling/          # [Extra] HPA
├── cicd/
│   ├── Jenkinsfile
│   └── jenkins/              # Dockerfile, plugins.txt
├── scripts/                  # up.sh, down.sh, create-secrets.sh
├── tests/
│   ├── stress/Dockerfile     # stress-ng image (copied from the previous VM project)
│   └── alerts/               # stress pods, pending pod, broken fluent-bit values, fill-disk.sh
└── docs/                     # architecture.md, alerting.md, lessons-learned.md
```

---

## 6. Phases

Estimated total effort: about 12–13 working days. The riskiest phases are **4 (Jenkins)** and **6 (EFK)**.

| Phase | Topic | Estimate |
|---|---|---|
| 0 | Laptop preparation, repo skeleton, app changes (`/metrics`, non-root frontend) | 1 day |
| 1 | Minikube cluster | 0.5 day |
| 2 | App on Kubernetes (manifests, Services, Ingress, NetworkPolicies) | 1.5 days |
| 3 | Persistent storage | 0.5 day |
| 4 | Jenkins CI/CD in the cluster | 2 days |
| 5 | Prometheus and Grafana | 1 day |
| 6 | EFK logging | 1.5 days |
| 7 | Alerting and alert tests | 1.5 days |
| 8 | Hardening, rebuild from nothing, README | 1 day |
| 9 | Review rehearsal | 1 day |
| 10 | **[Extra]** Trivy and HPA | 1 day |
| 11 | **[Bonus]** Sealed Secrets | 0.5 day |

---

### Phase 0: Laptop preparation and repo skeleton

**Goal:** tools are installed, the previous lab VMs are off, and the app source is in this repo, adapted for Kubernetes.

- [x] **0.1** Power off the previous lab VMs: `cd "<path-to-previous-vm-project>" && vagrant halt`.
  **Check:** `VBoxManage list runningvms` prints nothing.
- [x] **0.2a** Install KVM and libvirt (what the `kvm2` driver uses to create the VM):
  ```bash
  sudo apt update
  sudo apt install qemu-system-x86 libvirt-daemon-system libvirt-clients
  sudo usermod -aG libvirt,kvm "$USER"
  ```
  - `qemu-system-x86`: the program that runs the VM, using the kernel's KVM module for speed. (Older guides call the package `qemu-kvm`; on newer Ubuntu that name is only a transitional alias.)
  - `libvirt-daemon-system`: the `libvirtd` service that manages VMs and their virtual networks. Minikube talks to it.
  - `libvirt-clients`: command-line tools such as `virsh` and `virt-host-validate`.
  - `usermod -aG libvirt,kvm "$USER"`: `-a` **appends** you to those groups (without `-a` you'd be removed from all others, including `sudo`), `-G` names the groups. Membership lets you use libvirt and `/dev/kvm` without `sudo`.

  **Log out and back in** (or reboot) so the new groups apply.
  **Check:**
  - `groups` lists `libvirt` and `kvm`.
  - `virt-host-validate qemu` shows `PASS` for "hardware virtualization" and "/dev/kvm exists". Warnings about IOMMU can be ignored.
  - `virsh -c qemu:///system list --all` runs **without** `sudo` and prints an empty table.
  - `virsh -c qemu:///system net-list --all` shows the `default` network as `active`. If it isn't: `virsh -c qemu:///system net-start default` and `virsh -c qemu:///system net-autostart default`.
- [x] **0.2b** Install `kubectl` (same minor version as Minikube's Kubernetes, ±1), `minikube` and `helm` from their official install pages. Minikube downloads its kvm2 driver itself on the first start.
  **Check:** `kubectl version --client`, `minikube version` and `helm version` each print a version.
- [x] **0.3** Install **k9s**, a terminal view of the cluster (download the `.deb` or binary from its GitHub releases page). It shows pods, logs and events live, and uses about 50 MB of RAM, so it's the one to use during the review.
  **Check:** `k9s version` prints a version. (It shows nothing useful until the cluster exists in Phase 1.)
  **Optional:** **Freelens** (a free desktop app like Lens; Lens itself now needs an account) for a graphical view while building. Close it before the review call.
- [x] **0.4** Copy the app source **without** build output or local environments. The trailing `/` means "copy the folder's contents"; the source folder is only read:
  ```bash
  SRC="<path-to-previous-vm-project>"
  mkdir -p app tests/stress
  rsync -a --exclude '.venv*' --exclude '.pytest_cache' --exclude '.ruff_cache' \
        --exclude '__pycache__' --exclude 'node_modules' --exclude 'dist' \
        "$SRC/backend/" app/backend/
  rsync -a --exclude 'node_modules' --exclude 'dist' "$SRC/frontend/" app/frontend/
  cp "$SRC/tests/stress/Dockerfile" tests/stress/Dockerfile
  ```
  **Check:** `git status` lists only source files. `ls -a app/backend` shows no `.venv-test`. `grep -rniE "password|token|webhook" app/` finds nothing secret.
- [x] **0.5** Swap the metrics paths (section 1). All edits are in the copy under `app/`:
  - `app/backend/app/main.py`: change `@app.get("/metrics")` (the JSON handler) to `@app.get("/api/metrics")`, and `@app.get("/prometheus")` to `@app.get("/metrics")`. Rename the functions to match, e.g. `ui_metrics` and `prometheus_metrics`.
  - `app/backend/tests/test_health.py`: every `get("/metrics", ...)` becomes `get("/api/metrics", ...)`, and every `get("/prometheus")` becomes `get("/metrics")`.
  - `app/frontend/src/App.tsx`: `fetch("/metrics")` becomes `fetch("/api/metrics")`.
  - `app/frontend/nginx.conf.template`: `location = /metrics` becomes `location = /api/metrics`, proxying to `http://${BACKEND_HOST}/api/metrics`.
  - `app/backend/Dockerfile`: add `ARG APP_VERSION=dev` and `ENV APP_VERSION=$APP_VERSION`, so the commit SHA is built into the image (used in Phase 4).

  **Check:** run the backend tests in a throwaway container, so nothing is installed on the laptop:
  ```bash
  docker run --rm -v "$PWD/app/backend":/app -w /app python:3.12.16-slim \
    sh -c "pip install -q -r requirements.txt -r requirements-dev.txt && pytest -q"
  ```
  All tests pass.
- [x] **0.6** Make the frontend run as non-root on port 8080, so the `app` namespace can enforce the `restricted` Pod Security level:
  - `app/frontend/nginx.conf.template`: `listen 80;` becomes `listen 8080;`.
  - `app/frontend/Dockerfile` (final stage):
    - Create and hand over the folders nginx writes to at runtime: `mkdir -p /run/nginx /etc/nginx/http.d /var/lib/nginx/tmp` and `chown -R nginx:nginx` on them. The start command writes `http.d/default.conf` and the pid file there.
    - `EXPOSE 8080`.
    - `USER` with the **numeric** ID of `nginx` (check it with `docker run --rm --entrypoint id <image> nginx`; usually 101). Kubernetes `runAsNonRoot` can only verify a numeric user.
  - The `user nginx;` line in `/etc/nginx/nginx.conf` then only prints a warning; it can stay.

  **Check:**
  ```bash
  docker build -t frontend-test app/frontend
  docker run --rm -d --name fe-test -e BACKEND_HOST=localhost:9 -e WEB_SERVER_NAME=test -p 18080:8080 frontend-test
  curl -sI http://localhost:18080/ | head -1    # HTTP/1.1 200 OK
  docker exec fe-test id                        # uid=101(nginx), not root
  docker logs fe-test                           # shows the access line for the curl
  docker rm -f fe-test
  ```
  If `docker logs` shows no access line, nginx is writing to a file: add `ln -sf /dev/stdout /var/log/nginx/access.log && ln -sf /dev/stderr /var/log/nginx/error.log` to the Dockerfile. Fluent Bit only sees stdout and stderr.
- [x] **0.7** Create the empty folders from section 5. Add `secrets/`, `*.local.yaml` and `.env` to `.gitignore`.

**Done when:** all tools work, the VMs are off, `app/` holds clean source, the backend tests pass, and the frontend image runs as non-root on 8080.

---

### Phase 1: Minikube cluster

**Goal:** a healthy one-node cluster with Ingress, a registry and metrics.

- [x] **1.1** Start the cluster:
  ```bash
  minikube start \
    --driver=kvm2 \
    --cpus=6 --memory=9216 --disk-size=40g \
    --container-runtime=docker \
    --cni=calico \
    --extra-config=controller-manager.bind-address=0.0.0.0 \
    --extra-config=scheduler.bind-address=0.0.0.0
  ```
  The two `--extra-config` flags let Prometheus scrape the controller manager and the scheduler, which otherwise listen only on 127.0.0.1.
  **Check:**
  - `kubectl get nodes` shows `minikube Ready`, and `kubectl get pods -n kube-system` shows `calico-node` Running.
  - `virsh -c qemu:///system list` shows the `minikube` VM `running`.
  - Optional: `minikube config set driver kvm2` makes kvm2 the default, so later `minikube` commands don't need the flag.
- [x] **1.2** Confirm that the node is isolated from your laptop. This is the reason for the VM driver:
  ```bash
  minikube ssh -- df -h      # a ~40 GB ext4 disk, usually /mnt/vda1 with kvm2. Write its mount point down.
  minikube ssh -- free -m    # ~8.8 GB total
  minikube ssh -- nproc      # 6
  ```
- [x] **1.3** Enable the addons: `minikube addons enable ingress`, then `registry`, then `metrics-server`.
  **Check:** `kubectl get pods -n ingress-nginx` shows the controller Running. `curl http://$(minikube ip):5000/v2/_catalog` returns `{"repositories":[]}`. `kubectl top nodes` shows numbers (allow 1–2 minutes).
  Also run `minikube addons list | grep -i ingress`. If your Minikube version now ships a different controller than ingress-nginx, note it: later steps refer to the `ingress-nginx` namespace and the `ingress-nginx-controller` Service.
- [x] **1.4** Add one line to the laptop's `/etc/hosts` (use the real `minikube ip`):
  `192.168.39.x app.k8s-observability.test grafana.k8s-observability.test prometheus.k8s-observability.test alertmanager.k8s-observability.test kibana.k8s-observability.test jenkins.k8s-observability.test`
- [x] **1.5** Practise the task's basic commands on `kube-system`: `get pods`, `get services`, `describe pod`, `logs`. Also try `kubectl get events -A --sort-by=.lastTimestamp`.
- [x] **1.6** Write down the versions (`minikube version`, `kubectl version`) for the README.

**Explain at the review:** control plane roles (API server, etcd, scheduler, controller manager, kubelet; see them with `kubectl get pods -n kube-system`), Kubernetes compared with VMs (benefits and drawbacks), and Minikube's limits compared with production (one node, so no real high availability or cross-node scheduling; hostPath storage; no cloud LoadBalancer; the addon Ingress, whose ingress-nginx controller is retired, where production would use a maintained controller such as Traefik or move to Gateway API; the API server is a single point of failure; resources shared with the laptop; Docker as the container runtime through the `cri-dockerd` shim, where production clusters use containerd directly).

**Done when:** the node is Ready, the 3 addons run, and `df` inside the node shows the 40 GB disk, not 246 GB.

---

### Phase 2: App on Kubernetes

**Goal:** backend ×1 and frontend ×2 run, reachable at `http://app.k8s-observability.test`, with internal traffic restricted.

- [x] **2.1** `manifests/namespaces/namespaces.yaml`: `app`, `cicd`, `monitoring`, `logging`, `stress-tests`, each with Pod Security Admission labels:
  - `app`: `pod-security.kubernetes.io/enforce: restricted`
  - `cicd`: `enforce: baseline`, `warn: restricted`
  - `monitoring`, `logging`, `stress-tests`: `enforce: privileged` (node-exporter and Fluent Bit read host folders; the stress pods run without limits on purpose)

  **Check:** `kubectl get ns --show-labels`.
- [x] **2.2** Build the first images inside the node and push them to the registry:
  ```bash
  minikube image build -t localhost:5000/backend:0.1.0 --build-opt=build-arg=APP_VERSION=0.1.0 app/backend
  minikube image build -t localhost:5000/frontend:0.1.0 app/frontend
  minikube ssh -- docker push localhost:5000/backend:0.1.0
  minikube ssh -- docker push localhost:5000/frontend:0.1.0
  ```
  **Check:** `curl http://$(minikube ip):5000/v2/_catalog` lists `backend` and `frontend`.
- [x] **2.3** `manifests/backend/`:
  - Deployment: `replicas: 1`, image `localhost:5000/backend:0.1.0`, container port 8080 named `http`.
  - Resources: requests `50m`/`128Mi`, limits `250m`/`256Mi`.
  - Probes, all `httpGet /health`: `startupProbe` (allows up to about 30 s to start), `readinessProbe` and `livenessProbe`.
  - Rolling update strategy: `maxSurge: 1`, `maxUnavailable: 0`, so there is no downtime with one replica.
  - Pod security: `runAsNonRoot: true`, `runAsUser: 1000`, `allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true` (with an `emptyDir` at `/tmp`), `capabilities.drop: [ALL]`, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false`.
  - Service: type `ClusterIP`, name `backend`, port 8080, labelled `app: backend` so the ServiceMonitor can find it in Phase 5.
- [x] **2.4** `manifests/frontend/`:
  - ConfigMap `frontend-config`: `BACKEND_HOST=backend.app.svc.cluster.local:8080`.
  - Deployment: `replicas: 2`, container port 8080 named `http`, `WEB_SERVER_NAME` filled from the Downward API (`fieldRef: metadata.name`, the pod's own name).
  - **Init container** `wait-for-backend` (busybox): `until wget -qO- -T 2 http://backend.app.svc.cluster.local:8080/health; do sleep 2; done`. It waits until a backend pod actually answers. (`nslookup` would succeed too early: the Service's DNS name exists as soon as the Service does, even with no backend pod running.) This is the init container example for the review.
  - Resources: requests `20m`/`32Mi`, limits `200m`/`128Mi`.
  - Probes: `httpGet /` on port `http`.
  - Rolling update strategy: `maxSurge: 1`, `maxUnavailable: 0`.
  - Security context, needed by the `restricted` level, **on both containers including the init container**: `runAsNonRoot: true`, `runAsUser: 101` for nginx (`65534` for busybox, the `nobody` user), `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false`.
  - Service: type `ClusterIP`, name `frontend`, `port: 80` → `targetPort: http` (8080). Clients still use port 80.
  - Ingress: `ingressClassName: nginx`, host `app.k8s-observability.test` → `frontend:80`.
- [x] **2.5** Apply in order (namespaces, then backend, then frontend) with `kubectl apply -f manifests/<dir>/`.
  **Check:**
  - `kubectl apply` prints no `violates PodSecurity "restricted"` errors. If it does, the message names the missing field.
  - `kubectl get deploy -n app` shows `backend 1/1` and `frontend 2/2`.
  - `kubectl get pods -n app -o wide` shows 3 pods Running.
  - `kubectl get endpoints -n app` shows 1 backend IP and 2 frontend IPs.
- [x] **2.6** Internal communication:
  - `kubectl -n app exec deploy/frontend -c frontend -- wget -qO- http://backend:8080/health` returns `{"status":"ok"}`.
  - `kubectl -n app exec deploy/frontend -c frontend -- wget -qO- http://backend:8080/metrics | head` shows `# HELP` lines (Prometheus text format).
- [x] **2.7** External access and load balancing: open `http://app.k8s-observability.test`. Then run `for i in $(seq 6); do curl -s http://app.k8s-observability.test/api/metrics | grep -o '"responding_web_server":"[^"]*"'; done`.
  **Check:**
  - Both frontend pod names appear.
  - `curl -s http://app.k8s-observability.test/metrics | head -c 80` shows `<!doctype html>`, not Prometheus text. nginx proxies only `/api/metrics`, so other paths get the React page.
- [x] **2.8** NetworkPolicies in `manifests/security/app-networkpolicies.yaml`:
  - `default-deny-ingress` for every pod in `app`
  - allow `ingress-nginx` namespace → frontend:8080 (a policy uses the pod's port, not the Service's 80)
  - allow frontend pods → backend:8080 (the init container check and the `/api/metrics` proxy)
  - allow `monitoring` namespace → backend:8080 (for the `/metrics` scrape)

  **Check:**
  - Steps 2.6 and 2.7 still work.
  - `kubectl run np-test -n default --rm -it --image=busybox --restart=Never -- wget -T 3 -qO- http://backend.app:8080/health` **times out**.
- [x] **2.9** Troubleshooting drill (practice for the review):
  1. Set a wrong image tag (`kubectl -n app set image deploy/backend backend=localhost:5000/backend:nope`).
  2. Watch `ImagePullBackOff` with `kubectl get pods`, `kubectl describe pod` (Events at the bottom) and `kubectl get events -n app`.
  3. Fix it with `kubectl -n app rollout undo deploy/backend`.

  **Check:** `rollout status` succeeds. Because `maxUnavailable: 0`, the old pod kept serving the whole time.

**Explain at the review:** namespaces; Pod Security levels (`privileged`, `baseline`, `restricted`) and why `app` gets the strictest; the networking model (every pod gets its own IP, any pod can reach any pod without NAT, Calico routes between nodes); kube-proxy (programs iptables rules so a Service's virtual IP is spread over its endpoints); ClusterIP vs NodePort vs LoadBalancer and why these use ClusterIP plus Ingress; probes; requests vs limits and OOMKilled; init containers; network policies.

**Done when:** the site works through Ingress, both frontend pods answer, and the deny test times out.

---

### Phase 3: Persistent storage

**Goal:** the review can see static and dynamic provisioning, and data survives a pod deletion.

- [x] **3.1** Inspect the default StorageClass: `kubectl get storageclass` shows `standard (default)`, provisioner `k8s.io/minikube-hostpath`, reclaim policy `Delete`.
- [x] **3.2** `manifests/storage/jenkins-pv.yaml`: a **static** PV with `capacity: 5Gi`, `accessModes: [ReadWriteOnce]`, `storageClassName: manual`, `persistentVolumeReclaimPolicy: Retain` and `hostPath: /data/jenkins-home`. Minikube keeps `/data` across restarts.
- [x] **3.3** `manifests/cicd/jenkins-pvc.yaml`: a PVC in `cicd` with `storageClassName: manual`, 5Gi, RWO.
  **Check:** `kubectl get pv,pvc -A` shows the pair **Bound** to each other.
- [x] **3.4** Persistence test with a throwaway PVC from `standard` (dynamic):
  1. Create a pod that writes `date > /data/proof`.
  2. Delete the pod and create it again.
  3. `cat /data/proof` still shows the old date.

  Delete the test PVC afterwards.
- [x] **3.5** Note for later phases: Elasticsearch (`volumeClaimTemplates`), Prometheus, Grafana and Alertmanager use **dynamic** PVCs from `standard`.

**Explain at the review:**
- **Why persistent storage:** containers are disposable, so without it Jenkins jobs, metrics and logs disappear on a restart.
- **Access modes:** RWO (one node can mount it read-write), ROX (many nodes read-only), RWX (many nodes read-write). Everything here is RWO: single-writer apps and one node, and the hostpath provisioner offers nothing more.
- **Data loss on rescheduling:** hostPath data stays on its node. Production uses network or CSI storage that can follow the pod, plus Elasticsearch replicas, `Retain` reclaim policies and backups (Velero or snapshots).

**Done when:** the static and dynamic PVCs are Bound and the persistence test passes.

---

### Phase 4: Jenkins CI/CD in the cluster (riskiest)

**Goal:** a push to git builds, tests and deploys a new version to `app`, and a failed deploy rolls back.

- [x] **4.1** `cicd/jenkins/Dockerfile`: `FROM jenkins/jenkins:<pinned LTS>-jdk21`, then `jenkins-plugin-cli -f plugins.txt`. Pin these plugins: `kubernetes`, `workflow-aggregator`, `git`, `configuration-as-code`, `job-dsl`, `credentials-binding`, `pipeline-stage-view`. Build it with `minikube image build`, then push it to `localhost:5000/jenkins:<tag>`.
- [x] **4.2** `scripts/create-secrets.sh`: asks for each value with `read -rs`, then runs `kubectl create secret generic ... --dry-run=client -o yaml | kubectl apply -f -`. Running it again **rotates** the values.
  - `cicd/jenkins-admin`: key `password`
  - `cicd/git-credentials`: keys `username` and `token` (a read-only access token for the repo)
  - `monitoring/grafana-admin`: keys `admin-user` and `admin-password`
  - `monitoring/alertmanager-discord`: keys `webhook-url` and optionally `critical-webhook-url` (used in Phase 7)

  **Check:** `kubectl get secrets -A | grep -E "jenkins|git|grafana|discord"`. `git grep -nI "discord.com/api"` finds nothing.
- [x] **4.3** RBAC in `manifests/cicd/rbac.yaml`, with least privilege:
  - ServiceAccount `jenkins` (the controller), with a Role in `cicd` on `pods`, `pods/exec` and `pods/log` (create, delete, get, list, watch), plus `events` (get, list). The Kubernetes plugin uses it to start agent pods.
  - ServiceAccount `jenkins-deployer` (used by agent pods), with a Role **in `app`** on `deployments` (get, list, watch, patch, update) and `replicasets` and `pods` (get, list, watch). The RoleBinding lives in `app` and names the ServiceAccount from `cicd`.

  **Check:**
  ```bash
  kubectl auth can-i patch deployments -n app --as=system:serviceaccount:cicd:jenkins-deployer      # yes
  kubectl auth can-i get secrets -n app --as=system:serviceaccount:cicd:jenkins-deployer           # no
  kubectl auth can-i patch deployments -n monitoring --as=system:serviceaccount:cicd:jenkins-deployer  # no
  ```
- [x] **4.4** ConfigMap `jenkins-casc` holding the Configuration-as-Code YAML:
  - Admin user with password `${JENKINS_ADMIN_PASSWORD}`
  - `numExecutors: 0` (builds run only in agent pods)
  - Kubernetes cloud: namespace `cicd`, `jenkinsUrl: http://jenkins.cicd.svc.cluster.local:8080`, `webSocket: true` (no port 50000 needed)
  - Credential `git` built from the environment variables
  - One pipeline job (Job DSL) that reads `cicd/Jenkinsfile` from your repo URL, with `pollSCM('H/2 * * * *')`
- [x] **4.5** Jenkins Deployment in `manifests/cicd/`:
  - `replicas: 1`, `strategy: Recreate` (an RWO volume can't be mounted by two pods during a rolling update)
  - `serviceAccountName: jenkins`
  - **Init container** `fix-permissions` (busybox, runs as root): `chown -R 1000:1000 /var/jenkins_home`, because a hostPath PV starts owned by root
  - Jenkins runs as UID 1000 with `fsGroup: 1000`
  - Secrets passed as **environment variables** with `secretKeyRef` (`JENKINS_ADMIN_PASSWORD`, `GIT_USERNAME`, `GIT_TOKEN`)
  - `CASC_JENKINS_CONFIG` pointing at the mounted ConfigMap
  - `JAVA_OPTS=-Xmx768m`; resources requests `500m`/`1Gi`, limits `1500m`/`1536Mi`
  - Readiness probe on `/login`
  - Service `jenkins:8080`, Ingress `jenkins.k8s-observability.test`

  **Check:** you can log in at `http://jenkins.k8s-observability.test`, and the job exists without any clicking.
- [x] **4.6** `cicd/Jenkinsfile`. The `podTemplate` (inline YAML, `serviceAccountName: jenkins-deployer`) has one container per tool:

  | Container | Used for |
  |---|---|
  | `python:3.12.16-slim` | ruff and pytest |
  | `node:24.23.0-alpine` | `npm ci` and `npm run lint` |
  | `kaniko-backend`: `gcr.io/kaniko-project/executor:v1.23.2-debug` | building the backend image |
  | `kaniko-frontend`: the same image | building the frontend image |
  | `alpine/k8s:<your cluster version>` (has `kubectl`, `sh` and `curl`) | deploying and the smoke test |

  Avoid `bitnami/kubectl`: Bitnami moved most free images to a legacy repository in 2025.
  The two Kaniko containers idle with `command: ["/busybox/cat"]` and `tty: true` until their stage uses them, which costs almost no RAM.
  Resources:
  - each Kaniko container: request `256Mi`, limit `1536Mi`
  - the other containers: request `128Mi`, limit `512Mi`

  Requests stay small because the scheduler places the pod by requests. Limits must still cover a real build. The `cicd` quota counts limits (Phase 8.1).

  Stages: `Checkout → Quality → Build & Push → Deploy → Smoke`.
  - **Build & Push:** `container('kaniko-backend')` builds the backend, then `container('kaniko-frontend')` builds the frontend, one after the other (not in parallel, to save RAM). **Don't** use `--cleanup`: each container builds only once, so there's nothing to clean, and `--cleanup` would delete `/workspace` and break the container. Push to `registry.kube-system.svc.cluster.local/<name>:${SHA}` with `--insecure` (the registry is HTTP inside the cluster). Pass `--build-arg APP_VERSION=${SHA}` for the backend.
  - **Deploy:**
    1. `kubectl -n app set image deploy/backend backend=localhost:5000/backend:${SHA}`. The node pulls the same registry through `localhost:5000`. Do the same for the frontend.
    2. `kubectl annotate ... kubernetes.io/change-cause="build ${BUILD_NUMBER} ${SHA}"`
    3. `kubectl rollout status --timeout=120s` for each Deployment.
  - **Smoke:** call `curl -sf -H "Host: app.k8s-observability.test" http://ingress-nginx-controller.ingress-nginx.svc/api/metrics` 6 times. Check that `version` equals the SHA and that both frontend pod names answer. Going through ingress-nginx passes the NetworkPolicy.
  - **Automatic rollback:** in the pipeline's `post { failure { ... } }` block, if Deploy had started, run `kubectl -n app rollout undo` on both Deployments. That covers a failed rollout **and** a failed smoke test.
  - **Demo switch:** a boolean parameter `BREAK_DEPLOY` (default false) deploys the tag `does-not-exist`. It shows a failed deploy and the automatic rollback even though the tests pass.
- [x] **4.7** Test the pipeline. Commit a small visible change and push it.
  **Check:**
  - The build starts within about 2 minutes, and all stages are green.
  - `kubectl -n app rollout history deploy/backend` shows the new change cause.
  - The site shows the new version.
- [x] **4.8** Test a failed deploy: run the job with `BREAK_DEPLOY=true`.
  **Check:** the Deploy stage fails and the log shows `rollout undo`. The site never stopped working; old pods stay up because `maxUnavailable: 0`. `kubectl -n app get deploy` shows the previous image again.
- [x] **4.9** Persistence check: `kubectl -n cicd delete pod -l app=jenkins`.
  **Check:** the new pod still has the build history (it lives on the static PV).

**Explain at the review:** why Jenkins (you know it; Configuration as Code makes it reproducible; the Kubernetes plugin runs each build in a fresh, throwaway pod) compared with GitLab CI or Argo CD; RBAC with the two ServiceAccounts; how secrets reach the pipeline and how to rotate them; Kubernetes Secrets are only base64-encoded (production would use etcd encryption, Sealed Secrets or External Secrets with Vault); rolling updates, `rollout undo` and `rollout history`.

**Done when:** a push deploys automatically, and a broken deploy rolls back by itself.

---

### Phase 5: Prometheus and Grafana

**Goal:** every target is UP, the custom metric is in Prometheus, and three Grafana dashboards are loaded from files.

- [x] **5.1** `helm repo add prometheus-community https://prometheus-community.github.io/helm-charts && helm repo update`
- [x] **5.2** `manifests/monitoring/kube-prometheus-stack-values.yaml`. Pin the chart version in the README.
  - `defaultRules.create: false`. Phase 7 writes our own rules; the defaults fire noisy false alarms on Minikube.
  - `kubeEtcd.enabled: false` and `kubeProxy.enabled: false`. Their metrics listen only on 127.0.0.1 in Minikube; document this as a known limit.
  - `prometheus.prometheusSpec`:
    - `serviceMonitorSelectorNilUsesHelmValues: false`, `podMonitorSelectorNilUsesHelmValues: false` and `ruleSelectorNilUsesHelmValues: false` (pick up our ServiceMonitors and rules too)
    - `retention: 7d`, `retentionSize: 4GB`
    - 5Gi PVC from `standard`; resources requests `200m`/`512Mi`, limits `1`/`1Gi`
  - `grafana`:
    - `admin.existingSecret: grafana-admin`
    - `persistence.enabled: true` (1Gi)
    - The dashboard sidecar is on by default: it loads ConfigMaps labelled `grafana_dashboard: "1"`
    - Ingress `grafana.k8s-observability.test`
  - `alertmanager`: 1Gi PVC, Ingress `alertmanager.k8s-observability.test`. Phase 7 adds the routes.
  - Ingress `prometheus.k8s-observability.test` for Prometheus.
  - Resource limits on every component.
- [x] **5.3** `helm install kps prometheus-community/kube-prometheus-stack -n monitoring --version <pin> -f manifests/monitoring/kube-prometheus-stack-values.yaml`
  **Check:** `kubectl get pods -n monitoring` shows everything Running. `http://prometheus.k8s-observability.test/targets` shows apiserver, kubelet (with cAdvisor), node-exporter, kube-state-metrics, scheduler and controller manager all UP.
- [x] **5.4** `manifests/backend/servicemonitor.yaml`:
  - selects `app: backend` in namespace `app`
  - `port: http`, `path: /metrics`, `interval: 15s`

  **Check:**
  - The target `serviceMonitor/app/backend` is UP.
  - In Prometheus, `sum by (responding_web_server)(app_metrics_served_total)` shows **two frontend pod names**. Refresh the site a few times first.
- [x] **5.5** Dashboards: build each one in the UI, export the JSON, and save it as a ConfigMap in `manifests/monitoring/dashboards/` with label `grafana_dashboard: "1"`:

  | Dashboard | Panels |
  |---|---|
  | **Cluster Performance** | node CPU %, memory %, disk %; pods by phase (`kube_pod_status_phase`); total restarts; API server request rate and errors |
  | **Pod and Container** | variables for namespace, pod and container; CPU against request and limit; memory working set against limit; restarts; network receive and transmit (`container_network_*`) |
  | **Application Performance** | port the VM lab's `app.json` (same metric names): request rate per path, p95 latency (`histogram_quantile`), 5xx error rate, the custom metric per frontend pod |

  **Check:** delete the Grafana pod. After it restarts, all three dashboards are still there, so they load from git, not from manual clicks.

**Explain at the review:**
- **Operators:** the Prometheus Operator watches `ServiceMonitor`, `PrometheusRule` and `Prometheus` objects and writes the real Prometheus configuration for you. It is a controller that holds operations knowledge.
- **Service discovery:** Prometheus uses `kubernetes_sd` to list endpoints from the API server. Typical problems: a label selector mismatch, a missing named port, a wrong path (the original app served JSON at `/metrics`, which is why Phase 0 moved it), a NetworkPolicy blocking the scrape, components bound to 127.0.0.1. Check `/targets` and `/service-discovery`.
- **Adding a custom metric:** show the `Counter` in `main.py`, then the scrape.

**Done when:** all targets are UP and the three dashboards come back after a Grafana restart.

---

### Phase 6: EFK logging (risky)

**Goal:** Kibana shows node logs, application logs and container logs, with retention configured.

- [x] **6.1** `manifests/logging/elasticsearch.yaml`:
  - Two StatefulSets, `es-master` (`node.roles: [master, data, ingest]`) and `es-data` (`node.roles: [data, ingest]`), 1 replica each.
  - Image `docker.elastic.co/elasticsearch/elasticsearch:8.19.x`; the VM lab used `8.19.26`, so pin the same or the newest 8.19 patch.
  - Settings:
    - `discovery.seed_hosts: es-master-headless`, `cluster.initial_master_nodes: es-master-0`
    - `xpack.security.enabled: false` (lab only; access limited by NetworkPolicy in Phase 8; documented)
    - `node.store.allow_mmap: false` (avoids a **privileged** init container to set `vm.max_map_count`)
    - `xpack.ml.enabled: false` (machine learning isn't used and costs memory)
    - `ES_JAVA_OPTS=-Xms384m -Xmx384m` (the heap that worked in the previous VM lab)
  - Resources: requests = limits = `1152Mi` memory. Equal values give the **Guaranteed** QoS class, so this pod is evicted last.
  - `volumeClaimTemplates`: 5Gi RWO, plus `fsGroup: 1000`.
  - Services: a headless one per StatefulSet, plus `elasticsearch:9200` pointing at both.

  **Check:** `kubectl -n logging exec es-master-0 -- curl -s localhost:9200/_cluster/health?pretty` shows `"status":"green"` and `"number_of_nodes":2`.
- [x] **6.2** `manifests/logging/es-setup-job.yaml`: a Job (curl image) that safely re-applies:
  - an ILM policy `logs-7d` (delete after 7 days)
  - an index template for `k8s-logs-*` and `node-logs-*` (`number_of_replicas: 1`, with the ILM policy)

  **Check:** `curl .../_ilm/policy/logs-7d` and `.../_index_template` return them.
- [x] **6.3** Kibana Deployment:
  - 1 replica, `ELASTICSEARCH_HOSTS=http://elasticsearch:9200`
  - `NODE_OPTIONS=--max-old-space-size=512`: caps Kibana's Node.js heap. Don't go lower without measuring; Kibana gets slow or restarts once it holds dashboards.
  - limit `1Gi`, readiness probe on `/api/status`
  - Service, Ingress `kibana.k8s-observability.test`

  **Check:** Kibana opens in about 2 minutes.
- [x] **6.4** Fluent Bit (`helm repo add fluent https://fluent.github.io/helm-charts`), values in `manifests/logging/fluent-bit-values.yaml`, pinned chart version:
  - Inputs:
    - `tail` on `/var/log/containers/*.log` (multiline parser `docker, cri`)
    - `systemd` on `kubelet.service` and `docker.service`. Check where the node keeps its journal first: `minikube ssh -- ls /var/log/journal /run/log/journal`
  - Filter `kubernetes` with `Merge_Log On`, so the backend's JSON fields (`status`, `path`, `level`) become searchable.
  - Outputs, both with `Suppress_Type_Name On` and `Retry_Limit 5`:
    - container logs → `es` with `Logstash_Format On`, `Logstash_Prefix k8s-logs`
    - systemd logs → `node-logs`
  - `Mem_Buf_Limit 5MB`; resources limit `128Mi`; `serviceMonitor.enabled: true` (metrics port 2020)

  **Check:**
  - `curl .../_cat/indices?v` shows `k8s-logs-YYYY.MM.DD` and `node-logs-YYYY.MM.DD`.
  - In Prometheus, `{__name__=~"fluentbit_.*"}` returns series. **Write down the exact metric names** for Phase 7.
- [x] **6.5** Elasticsearch exporter: Helm chart `prometheus-community/prometheus-elasticsearch-exporter` in `logging`, with `es.uri: http://elasticsearch:9200` and `serviceMonitor.enabled: true`.
  **Check:** `elasticsearch_cluster_health_status{color="green"}` equals 1.
- [x] **6.6** Kibana data views `k8s-logs-*` and `node-logs-*`, then the dashboards:

  | Dashboard | Content |
  |---|---|
  | **Cluster Logs** | `node-logs-*` (kubelet, docker) plus `k8s-logs-*` where `kubernetes.namespace_name: kube-system`; log volume over time per component; a table of errors |
  | **Application Logs** | `kubernetes.namespace_name: app`: requests by `status`, errors (`level: ERROR` or `status >= 500`), a table of backend access logs, nginx access logs |
  | **Pod and Container Logs** | controls for namespace, pod and container; stdout vs stderr (`stream`); a log table |

  Export them (Saved Objects → Export) to `manifests/logging/kibana/dashboards.ndjson`. Add an import step to `up.sh` that calls `/api/saved_objects/_import?overwrite=true`.
  **Check:** run `kubectl -n app logs deploy/backend`, open the site, then confirm the request appears in Application Logs within about 30 s.

**Explain at the review:**
- **Deployment vs StatefulSet:** Elasticsearch needs stable names (`es-master-0`) and its own disk per pod, which a StatefulSet gives. The backend is stateless and interchangeable, so a Deployment fits.
- **Log rotation and retention, in layers:** the kubelet rotates container logs (10 Mi × 5 files by default), Fluent Bit caps its memory buffer, Elasticsearch deletes indices after 7 days (ILM) with one index per day, PVC size limits, and Elasticsearch disk watermarks (85% low, 90% high, 95% read-only).

**Done when:** the cluster is green with 2 nodes, both index families exist, and the 3 dashboards can be re-imported from git.

---

### Phase 7: Alerting

**Goal:** all 9 required alerts fire and resolve, and notifications reach Discord with grouping and throttling.

- [x] **7.1** Alertmanager settings in the kube-prometheus-stack values:
  - `alertmanagerSpec.secrets: [alertmanager-discord]`. The Secret is mounted **as a volume** at `/etc/alertmanager/secrets/alertmanager-discord/`.
  - Receivers use `discord_configs` with `webhook_url_file` pointing at that file, so the URL never appears in git.
  - Route: `group_by: [alertname, namespace]`, `group_wait: 30s`, `group_interval: 5m`, `repeat_interval: 4h`.
  - Child route `severity="critical"` → the critical receiver, with `group_wait: 10s` and `repeat_interval: 1h`.
  - `inhibit_rules`: when a `critical` alert fires, mute `warning` alerts with the same `alertname` and `namespace`.

  **Check:** `http://alertmanager.k8s-observability.test/#/status` shows the loaded configuration, and the route tree is as above.
- [x] **7.2** `manifests/monitoring/alerts/cluster-alerts.yaml` (a `PrometheusRule`). Add `summary` and `description` annotations to every rule.

  | Alert | Expression (check names in Prometheus first) | `for` | Severity |
  |---|---|---|---|
  | NodeHighCPU | `100 * (1 - avg by(instance)(rate(node_cpu_seconds_total{mode="idle"}[2m]))) > 80` | 5m | warning |
  | NodeLowDisk | `min by(instance)(node_filesystem_avail_bytes{fstype=~"ext4\|xfs"} / node_filesystem_size_bytes{fstype=~"ext4\|xfs"}) < 0.20` | 1m | critical |
  | NodeHighMemory | `1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes > 0.90` | 5m | warning |
  | PodFrequentRestarts | `increase(kube_pod_container_status_restarts_total[15m]) > 3` | 0m | warning |
  | ContainerMemoryNearLimit | `max by(namespace,pod,container)(container_memory_working_set_bytes{container!="",container!="POD"}) / max by(namespace,pod,container)(kube_pod_container_resource_limits{resource="memory"} > 0) > 0.80` | 1m | warning |
  | PodPendingTooLong | `max by(namespace,pod)(kube_pod_status_phase{phase="Pending"}) == 1` | 5m | warning |
  | KubeAPIServerDown | `absent(up{job="apiserver"} == 1)` | 1m | critical |
  | ElasticsearchNotGreen | `elasticsearch_cluster_health_status{color=~"yellow\|red"} == 1` | 1m | critical |
  | FluentBitOutputErrors | `increase(fluentbit_output_errors_total[5m]) > 0 or increase(fluentbit_output_retries_failed_total[5m]) > 0` | 1m | warning |
  | FluentBitNoContainerLogs | `sum(rate(fluentbit_input_records_total{name=~"tail.*"}[5m])) == 0` | 5m | warning |

  Notes on the expressions:
  - **NodeLowDisk:** Minikube mounts the same disk at several paths (`/var/lib/docker`, `/data`, …), so the raw expression returns one series per path. `min by(instance)` turns them into **one** alert per node.
  - **ContainerMemoryNearLimit:** `container!="POD"` drops the pause container. `> 0` skips containers with no limit, which would otherwise divide by nothing.
  - **FluentBitNoContainerLogs:** a **wrong log path** (the Testing.md example) produces no error metric, only silence. This alert catches the silence; the error alert catches a broken output.
  **Check:** `http://prometheus.k8s-observability.test/alerts` lists every rule as inactive (green).
- [x] **7.3** Test files in `tests/alerts/`: CPU, memory and container-memory stress pods, `insufficient-resources-pod.yaml`, `fluent-bit-broken-values.yaml` and `fill-disk.sh`. Load the stress image into the node once: `minikube image build -t stress-ng:local tests/stress` (pods use `imagePullPolicy: Never`).
- [x] **7.4** Run every test from **section 7** one at a time.
  **Check, for each test:** Prometheus shows the alert Pending, then Firing; Alertmanager shows it; Discord receives a FIRING message, then a RESOLVED message after cleanup.
- [x] **7.5** Throttling demo: start the restart test with **two** crashing pods. **Check:** Discord gets **one** grouped message, not two.

**Explain at the review:**
- **The alert path:** rule → Pending (during `for`) → Firing → Alertmanager groups, waits, inhibits → receiver → repeat interval.
- **Debugging CrashLoopBackOff:** `kubectl get pods` (RESTARTS column), `describe pod` (Last State, Exit Code, Events), `logs --previous`, then check the probes and resources.
- **Debugging Pending:** `describe pod` shows `FailedScheduling: Insufficient cpu`. Fix it by lowering requests, freeing capacity or adding nodes.

**Done when:** all 9 required alerts (plus the extra Fluent Bit one) have fired and resolved in Discord.

---

### Phase 8: Hardening, rebuild from nothing, README

**Goal:** the repo is clean, secure enough to explain, and rebuilds from nothing with one command.

- [x] **8.1** `manifests/security/`:
  - `LimitRange` (default requests and limits) and `ResourceQuota` for `app` and `cicd`
  - **Size the `cicd` quota for a build, not only for Jenkins at rest.** The quota adds up **limits**, not real use. It counts the controller (1.5 Gi) **plus** a running agent pod (about 4.5 Gi of limits: two Kaniko containers at 1.5 Gi each, even though only one works at a time, plus the others and Trivy in Phase 10). Use at least `limits.memory: 7Gi` and `limits.cpu: "6"`, or the agent pod is refused and the build hangs waiting.
  - With a quota on limits, **every** container needs limits, including the `jnlp` container that the Kubernetes plugin adds to each agent pod. The `LimitRange` defaults cover it.
  - NetworkPolicy in `logging`: Elasticsearch on 9200 only from `logging` pods; Kibana only from `ingress-nginx`; the exporter and Fluent Bit metrics from `monitoring`

  **Check:** run a Jenkins build **after** applying the quota. The agent pod starts. If it doesn't, `kubectl -n cicd get events` shows `exceeded quota`.
- [x] **8.2** Pod Security check (the labels were set in Phase 2.1):
  - `kubectl label --dry-run=server --overwrite ns cicd pod-security.kubernetes.io/enforce=restricted` lists which `cicd` pods would break under the strictest level. Write down why each one needs `baseline` (Jenkins' root init container, Kaniko runs as root).
  - `kubectl -n app exec deploy/frontend -c frontend -- id` and `kubectl -n app exec deploy/backend -- id` show `uid=101` and `uid=1000`, not `uid=0`.
- [x] **8.3** Secret check:
  - `git grep -nIiE "password|token|secret|webhook" -- . ':!plan.md'` shows only references by name.
  - No `kind: Secret` file with `data:` values is in git.
  - **Optional:** `trivy fs --scanners secret .`
- [x] **8.4** Write the scripts:
  - `scripts/versions.env`: single source of truth for pinned versions (`JENKINS_VERSION`, `KPS_CHART_VERSION`, `FLUENT_BIT_CHART_VERSION`, `ES_EXPORTER_CHART_VERSION`), sourced by `up.sh`. Pass `JENKINS_VERSION` via `--build-arg` to `cicd/jenkins/Dockerfile`, and add a 1-line check at the top of `up.sh` that `manifests/cicd/jenkins.yaml` matches `JENKINS_VERSION` so version drift fails fast before building.
  - `scripts/up.sh`: `minikube start` (flags as in 1.1) → addons → namespaces → `create-secrets.sh` (only if the secrets are missing) → build and push images → apply manifests (apply `manifests/storage/jenkins-pv.yaml` directly, not `test-pvc.yaml`; delete any existing `es-setup` Job before re-applying) → Helm installs (using pinned versions from `versions.env`) → wait for readiness → import Kibana dashboards → print the URLs
  - `scripts/down.sh`: `minikube stop` (keeps data) or `minikube delete` (wipes everything)
  - **Optional (only after Phase 10):** add `.github/dependabot.yml` (manual-merge PRs only) for automated weekly dependency update PRs.
- [x] **8.5** **Rebuild test, required:** `minikube delete`, then `./scripts/up.sh`.
  **Check:** the site, the Jenkins job, the 3 Grafana dashboards, the 3 Kibana dashboards and all alert rules return **without clicking**. (Lesson from the VM lab: test from nothing.)
- [x] **8.6** Write the README: overview and diagram, requirements (Linux with KVM and libvirt, 6 vCPU, 9 GB, 40 GB; VirtualBox as the fallback driver), setup (`up.sh`, `/etc/hosts`, secrets), usage (URL table, logins by secret name), alert tests, extras, cleanup. Write `docs/architecture.md`, `docs/alerting.md` and `docs/lessons-learned.md`. Add a short "why" comment on every non-obvious manifest field.

**Done when:** a clean rebuild passes your own run-through of Testing.md.

---

### Phase 9: Review rehearsal

**Goal:** you can answer every Testing.md question and run the demo without overloading the laptop.

- [ ] **9.1** Practise each "Student can explain" item using the coverage table (section 8). Put the answers in a private notes file, e.g. `review-script.md`, gitignored.
- [ ] **9.2** Do a full timed dry run with Discord screen sharing on (a call with a friend, or a second device), in this order:
  1. Cluster overview (in k9s)
  2. App and Ingress
  3. Storage
  4. **CI/CD demo**, including the rollback
  5. Grafana dashboards
  6. Kibana dashboards
  7. Alert tests, in the section 7 order
  8. Questions
- [ ] **9.3** Watch `htop` and `free -h` on the laptop during the dry run, especially during **test 5** (node memory), the moment the laptop loses the most RAM.
  **Decision rule for the VM size:**
  - Laptop `free -h` stays at **4 GB or more available** and screen sharing is smooth → keep `--memory=9216`.
  - Below about 4 GB, or screen sharing stutters → recreate the cluster with `--memory=8704` (`minikube delete`, change the flag in `up.sh`, run `./scripts/up.sh`), then repeat the dry run. Also check `kubectl top nodes` during a Jenkins build: below about 90% is fine.
  - Lowering the Discord resolution helps too. Scaling Jenkins to 0 does **not** help the laptop (section 4).

**Done when:** the dry run finishes without stalls and every alert fires on time.

---

### Phase 10: [Extra] Trivy and HPA

- [x] **10.1 Trivy in the pipeline:**
  - Add a `trivy` container to the pod template.
  - Add a `Scan` stage **after Build & Push and before Deploy**:
    - `trivy image --insecure --severity HIGH,CRITICAL --exit-code 0 registry.kube-system.svc.cluster.local/backend:${SHA}` (log only)
    - the same with `--severity CRITICAL --exit-code 1` (fails the build)
    - the same two commands for the frontend
  - Reuse the VM lab's `.trivyignore` approach: accepted findings, documented.

  **Check:** a clean run passes. Temporarily build from an old, vulnerable base image and confirm the pipeline stops **before** Deploy.
- [x] **10.2 HPA** in `manifests/autoscaling/frontend-hpa.yaml` (`autoscaling/v2`):
  - `minReplicas: 2`, `maxReplicas: 5`, CPU `averageUtilization: 50` (against the 20m request)
  - `behavior.scaleDown.stabilizationWindowSeconds: 60`, so the scale-down shows within the demo
- [x] **10.3** Load test: start 3 busybox pods that loop `wget -qO- --header "Host: app.k8s-observability.test" http://ingress-nginx-controller.ingress-nginx.svc/`. Going through ingress respects the NetworkPolicy.
  **Check:** `kubectl get hpa -n app -w` shows the replicas rising to 3–5. Delete the load pods, and within about 1–2 minutes the count returns to 2.
  - The Deployment keeps `replicas: 2`, so the review sees "2 at startup". Each `kubectl apply` resets it to 2, then the HPA adjusts it.

---

### Phase 11: [Bonus] Sealed Secrets (only after Phase 10)

**Goal:** secrets can live in git **encrypted**, and only this cluster can decrypt them. It's a stronger answer to "how do you manage and rotate secrets", and counts toward the Quality item for extra security.

The default behaviour must not change (task rule for bonuses): `create-secrets.sh` stays the default way to create secrets, and Sealed Secrets is an alternative you show.

- [ ] **11.1** Install the controller with its Helm chart (`sealed-secrets` in `kube-system`, pinned version, about 50 MB RAM), plus the `kubeseal` command-line tool on the laptop.
  **Check:** `kubectl -n kube-system get pods -l app.kubernetes.io/name=sealed-secrets` shows Running, and `kubeseal --fetch-cert` prints a certificate.
- [ ] **11.2** Seal one secret, e.g. the Grafana admin login:
  `kubectl create secret generic grafana-admin -n monitoring --from-literal=... --dry-run=client -o yaml | kubeseal -o yaml > manifests/security/sealed/grafana-admin.yaml`
  The output holds only encrypted values, so it is safe to commit. Watch out: the plain value passes through your shell history. Read it with `read -rs` first, as `create-secrets.sh` does.
  **Check:** `kubectl apply -f` the file. The controller creates a normal Secret, Grafana still logs in, and `git grep` finds no plain value.
- [ ] **11.3** Rotation demo: seal a new value, apply it, then `kubectl -n monitoring rollout restart deploy/kps-grafana`.
  **Check:** the new password works and the old one doesn't.
- [ ] **11.4** Back up the controller's private key **outside git** (`kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > ~/sealed-secrets-key-backup.yaml`). Without it, a `minikube delete` makes every sealed file unreadable. Treat the backup as a password.

**Explain at the review:** public-key encryption (anyone can seal with the public certificate; only the controller holds the private key); why this beats plain Secrets in git (base64 is not encryption); the trade-off (losing the key means losing every secret); alternatives (SOPS, External Secrets with Vault).

---

## 7. Alert test runbook (review-safe)

All load runs **inside the Minikube VM**, either as pods or via `minikube ssh`, so it can never use more than 6 vCPUs, 9 GB of RAM or the 40 GB virtual disk. Run the tests **one at a time** after the CI/CD demo. Clean up after each one.

| # | Alert | How (inside the node) | Fires after | Cleanup |
|---|---|---|---|---|
| 1 | Pod restarts | `kubectl run test-pod -n stress-tests --image=alpine --restart=Always -- /bin/sh -c "sleep 10; exit 1"` | ~3–4 min (4th restart; the back-off grows 10s, 20s, 40s…) | `kubectl delete pod test-pod -n stress-tests` |
| 2 | Container memory > 80% of limit | `kubectl apply -f tests/alerts/container-memory-stress.yaml` (`limits.memory: 512Mi`, `stress-ng --vm 1 --vm-bytes 430M --vm-keep --vm-hang 5 --timeout 240s`, ~84–88% of limit) | ~1.5 min | It stops by itself, then delete the pod |
| 3 | Pending > 5 min | `kubectl apply -f tests/alerts/insufficient-resources-pod.yaml` (requests `cpu: "20"`; the node has 6) | ~5.5 min. Run it **at the same time** as test 1 or 2 to save time; they are light | `kubectl delete -f ...` |
| 4 | Node CPU > 80% | Pod (no CPU limit) with `command: ["nice", "-n", "19", "stress-ng"]` and `args: ["--cpu", "6", "--cpu-load", "88", "--timeout", "420s"]`. `command` replaces the image's `stress-ng` entrypoint. | ~5.5 min | Stops by itself |
| 5 | Node memory > 90% | Run `minikube ssh -- free -m` and note *available* (A) and *total* (T). Pod with **no** requests or limits (BestEffort) running `stress-ng --vm 1 --vm-bytes <A − 0.07·T>M --vm-keep --vm-hang 5 --timeout 420s` | ~5.5 min | Stops by itself |
| 6 | Disk < 20% free | `minikube cp tests/alerts/fill-disk.sh /home/docker/fill-disk.sh`, then `minikube ssh -- sudo bash fill-disk.sh <mount from 1.2>`. It fills to **18% free** | ~1.5 min | `minikube ssh -- sudo rm <mount>/large_file.img` |
| 7 | Elasticsearch yellow | `kubectl -n logging scale statefulset es-data --replicas=0` | ~1.5 min | `--replicas=1`, then wait for green |
| 8 | Fluent Bit errors | `helm upgrade fluent-bit fluent/fluent-bit -n logging --version 0.59.0 -f manifests/logging/fluent-bit-values.yaml -f tests/alerts/fluent-bit-broken-values.yaml` (Elasticsearch port 9999). Wrong-path variant: `-f tests/alerts/fluent-bit-wrong-path-values.yaml` (`/var/log/nope/*.log`) triggers `FluentBitNoContainerLogs` after ~6 min | ~2 min | Run the same `helm upgrade --version 0.59.0` **without** the broken file |
| 9 | API server down (**last**) | `minikube ssh`, then **schedule the recovery first**: `sudo systemd-run --on-active=240 /bin/mv /etc/kubernetes/kube-apiserver.yaml.bak /etc/kubernetes/manifests/kube-apiserver.yaml`, then `sudo mv /etc/kubernetes/manifests/kube-apiserver.yaml /etc/kubernetes/kube-apiserver.yaml.bak`. The backup stays next to the manifests folder, not in `/tmp`, which can be cleaned. | ~2 min | Automatic after 4 min. Check with `kubectl get --raw /readyz` |

### Why these settings protect the laptop and the cluster

- **CPU (test 4):** at most 6 of 16 threads. `--cpu-load 88` plus `nice -n 19` (lowest priority) means the API server and Prometheus always win when they need CPU.
- **Memory (tests 2 and 5):** `--vm-hang 5` fills the memory once, then only re-touches it every 5 s. Without it, stress-ng rewrites memory non-stop and keeps a whole CPU busy for 7 minutes.
- **Memory (test 5):**
  - The target is about **93% used**: above the 90% threshold, but leaving about 600 MB free. That is well above the kubelet's 100 Mi eviction limit.
  - The pod is **BestEffort**, so if memory runs out, the kernel OOM killer and kubelet eviction pick the stress pod first, not Elasticsearch (which is Guaranteed).
  - If the alert doesn't fire, add about 200 MB. If the stress pod gets killed, remove about 200 MB.
- **Disk (test 6):**
  - 18% free means 82% used. That stays under Elasticsearch's 85% low watermark (no extra yellow alert) and the kubelet's 10–15% disk eviction limits.
  - `fallocate` reserves space without writing data, so the laptop disk barely grows.
  - If `df --output` isn't available in the node, compute the size by hand: `avail − 0.18 × size`.
- **API server (test 9):** `kubectl` and **`kubectl port-forward` stop working** during the test. Open Grafana, Prometheus and Alertmanager **through Ingress** (ingress-nginx keeps routing). Alertmanager still sends to Discord, because it doesn't need the API server.
- **Total alert section:** about 35–40 minutes. Tests 1+3 together, then 2, 4, 5, 6, 7, 8 and 9.

---

## 8. Testing.md coverage (Functional items)

| Testing.md item | Where | What to show or say |
|---|---|---|
| Architecture components (API server, etcd, controller manager, scheduler, kubelet) | Phase 1 | `kubectl get pods -n kube-system`; the kubelet is not a pod: `minikube ssh -- systemctl status kubelet` |
| Kubernetes vs VMs, benefits and drawbacks | Phase 1 | Compare with your previous 6-VM lab: self-healing, rolling updates, declared state, about half the RAM; against: complexity, a learning curve, more moving parts |
| Namespaces purpose | Phase 2.1 | `kubectl get ns --show-labels`: boundaries for RBAC, quotas, NetworkPolicies and Pod Security |
| Deployment vs StatefulSet | Phase 6.1 | Backend (interchangeable pods) vs `es-master-0` (stable name, its own PVC) |
| Networking model, pods across nodes | Phase 2 | Each pod has its own IP (`get pods -o wide`), no NAT between pods, Calico routes between nodes |
| kube-proxy and Service load balancing | Phase 2.7 | `get endpoints`; kube-proxy writes iptables rules that spread a Service IP over its ready pods |
| Operators | Phase 5 | `kubectl get servicemonitors,prometheusrules -A`: the operator turns them into Prometheus config |
| Minikube limits vs production | Phase 1, 5.2 | One node, no HA, hostPath storage, no cloud LoadBalancer, etcd and kube-proxy metrics on 127.0.0.1 |
| Probes | Phase 2.3–2.4 | Startup (slow boot), readiness (gets traffic or not), liveness (restart if stuck) in the backend manifest |
| Requests and limits, exceeding the memory limit (OOMKilled) | Phase 2.3, Phase 7 test 2 | Requests are for scheduling; over the CPU limit = throttled; over the memory limit = `OOMKilled`, exit code 137 |
| Init containers, with an example | Phase 2.4, 4.5 | `wait-for-backend` (waits for `/health`) and Jenkins `fix-permissions` (chown on the PV) |
| Backend and frontend manifests | Phase 2.3–2.4 | `manifests/backend/`, `manifests/frontend/` |
| Manifests applied and deployed | Phase 2.5 | `kubectl -n app get deploy,pods,svc,ingress` |
| 1 backend, 2 frontend replicas at startup | Phase 2.5 | `backend 1/1`, `frontend 2/2` |
| Services and Ingress: internal and external access | Phase 2.6–2.7 | `exec ... wget backend:8080/health`; the browser at `app.k8s-observability.test` showing both pod names |
| Troubleshooting with kubectl | Phase 2.9 | Bad tag → `ImagePullBackOff` → `describe`, `events`, `logs --previous` → `rollout undo` |
| NetworkPolicies and security | Phase 2.8, 8.1 | The deny test times out from `default`; read the allow rules aloud |
| ClusterIP vs NodePort vs LoadBalancer | Phase 2 | Everything is ClusterIP behind one Ingress; NodePort opens a port on every node; LoadBalancer needs a cloud |
| Why persistent storage matters | Phase 3 | Delete the Jenkins pod; the history survives |
| PVs and PVCs defined | Phase 3.2–3.5 | `kubectl get pv,pvc -A`: the static `manual` pair and the dynamic `standard` ones |
| RWO / ROX / RWX, with justification | Phase 3 | All RWO: single writers on one node; RWX needs NFS or CephFS |
| Data loss when a pod moves to another node | Phase 3, 6 | hostPath stays on the old node → network or CSI storage, Elasticsearch replicas, `Retain`, backups |
| CI/CD tool deployed in the cluster | Phase 4.5 | `kubectl -n cicd get deploy,pvc,ingress` |
| Why this CI/CD tool | Phase 4 | Familiar, Configuration as Code, a throwaway agent pod per build |
| CI/CD works with the cluster | Phase 4.3, 4.6–4.7 | A live push → new pods → new version on the site |
| Pipeline secrets, rotation | Phase 4.2, 4.5 | `create-secrets.sh` (re-run = rotate) + `rollout restart`; the deployer cannot read secrets (`auth can-i`) |
| Rolling updates, failed deploys, rollbacks | Phase 2.9, 4.6–4.8 | `maxUnavailable: 0`; `BREAK_DEPLOY=true` → automatic `rollout undo`; `rollout history` |
| Prometheus deployed and scraping | Phase 5.3 | The `/targets` page, all UP |
| Custom metrics implemented and scraped | Phase 0.5, 5.4 | The `Counter` in `main.py` → `curl backend:8080/metrics` → a query in Prometheus |
| Prometheus service discovery and its problems | Phase 5 | ServiceMonitor → `kubernetes_sd`; pitfalls: labels, port names, path, NetworkPolicy |
| 3 Grafana dashboards | Phase 5.5 | Delete the Grafana pod; they come back from ConfigMaps |
| EFK deployed, Fluent Bit collecting | Phase 6.1–6.4 | `_cluster/health` green with 2 nodes; `_cat/indices` |
| Log rotation, retention and storage | Phase 6.2 | kubelet 10 Mi × 5 → Fluent Bit buffer → ILM 7 days → disk watermarks |
| 3 Kibana dashboards | Phase 6.6 | Imported from `dashboards.ndjson` by `up.sh` |
| Alert rules and Alertmanager routing | Phase 7.1–7.2 | The `PrometheusRule` file and the Alertmanager status page (route tree) |
| Restart alert with grouping and throttling | Phase 7.1, 7.5 | Two crashing pods → one Discord message |
| 9 alerts (CPU, disk, memory, restarts, container memory, Pending, API server, Elasticsearch, Fluent Bit) | Phase 7.2, section 7 | The runbook, in order |
| RBAC importance and examples | Phase 4.3 | The two ServiceAccounts + three `kubectl auth can-i` answers |
| Network segmentation examples | Phase 2.8, 8.1 | `app` default-deny; Elasticsearch reachable only from `logging` |
| Kubernetes Secrets for sensitive data | Phase 4.2 | `kubectl get secrets -A` (names only); base64 is encoding, not encryption |
| Secrets as volumes **and** as environment variables | Phase 7.1, 4.5 | Alertmanager (file in a volume) vs Jenkins (`secretKeyRef` env) |
| No plain-text secrets in files | Phase 8.3 | The `git grep` check, live |
| Namespaces per component | Phase 2.1 | `app`, `cicd`, `monitoring`, `logging`, `stress-tests` |
| Debugging CrashLoopBackOff | Phase 7 test 1 | `get pods` (RESTARTS) → `describe` (Last State, exit code) → `logs --previous` |
| Debugging Pending (insufficient resources) | Phase 7 test 3 | `describe` → `FailedScheduling: Insufficient cpu` → lower requests or add capacity |
| Folder structure | Section 5, Phase 8 | `tree -L 2` |
| README | Phase 8.6 | Setup from nothing with `up.sh` |
| Well-organized, commented code | Phase 8.6 | "Why" comments in the manifests |

**Quality items:** Trivy (Phase 10.1), HPA (Phase 10.2–10.3). Extra technologies and security: Calico NetworkPolicies, Pod Security Admission (`restricted` for the app), non-root frontend, Discord routing with inhibition, auto-rollback, the Fluent Bit "silence" alert, and Sealed Secrets (Phase 11, Bonus).

---

## 9. Cost, security and cleanup

- **Cost:** everything runs locally, so it is free. Discord webhooks are free.
- **Security:**
  - Secrets exist only in the cluster, created by script, and are never in git.
  - Prometheus, Alertmanager and Kibana have **no login**. They are reachable only on minikube's private libvirt network (`mk-minikube`, usually `192.168.39.0/24`) from this laptop, not from the internet. Document this as lab-only.
  - Elasticsearch runs without security; NetworkPolicy limits who can reach it.
  - Treat the Discord webhook URL as a password.
- **Cleanup:**
  - `minikube stop`: pause and keep everything.
  - `minikube delete`: remove the VM, its disk and all data. Do this after the review, or before a rebuild test.
  - Removing the `/etc/hosts` line is optional.

## 10. Main risks

| Risk | Sign | Fallback |
|---|---|---|
| The laptop runs low on RAM during the review | Screen sharing stutters, `free -h` shows under 4 GB available | Decide it in the dry run, not on the day: recreate Minikube with `--memory=8704` (Phase 9.3). On the day: lower the Discord resolution and close other apps. Scaling Jenkins down doesn't help the laptop. |
| The memory test kills a real pod | Elasticsearch or Prometheus restarts | Lower `--vm-bytes` by 200 MB. Never put a memory limit on the stress pod (keep it BestEffort). |
| Kaniko image or push problems | The Build stage fails on push | Check `--insecure`, the registry Service DNS and `kubectl get svc -n kube-system registry`. |
| A Kaniko step won't start | `chdir to cwd ("/workspace") ... no such file or directory` | Someone added `--cleanup`. Remove it; each image has its own Kaniko container. |
| A Kaniko build includes files from the other image | Odd build errors in the second build | Both builds ran in the same Kaniko container. Check the `container('kaniko-...')` names in the Jenkinsfile. |
| The non-root frontend won't start | `CrashLoopBackOff`; logs say `Permission denied` on a folder | Add that folder to the `chown` in the Dockerfile (Phase 0.6), rebuild and test with `docker run` first. |
| Pod Security refuses a pod | `apply` or the ReplicaSet events say `violates PodSecurity "restricted"` | The message names the missing field; add it to the container's `securityContext`. |
| Jenkins agent pod never starts | The build waits for an executor; events say `exceeded quota` | Raise the `cicd` quota (Phase 8.1). |
| No Fluent Bit metric names match the rules | The alert never fires | Find the names with `{__name__=~"fluentbit_.*"}` and update the rule. |
| Minikube `df` mount point differs (`/mnt/vda1` with kvm2, `/mnt/sda1` with VirtualBox) | The disk test fills the wrong disk | Use the mount point from step 1.2 and filter rules by `fstype`, not by path. |
| `minikube start --driver=kvm2` fails | `permission denied` on the libvirt socket, or `network default is not active` | Most likely the new groups aren't applied yet: log out and in, then check `groups`. For the network: `virsh -c qemu:///system net-start default`. Still failing: fall back to `--driver=virtualbox` (section 2). |
| A VirtualBox VM refuses to start later | VirtualBox error `VERR_SVM_IN_USE` | The Minikube KVM VM is running. `minikube stop` first. |
