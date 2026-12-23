# Architecture

## 1. Cluster Platform

- **Minikube with `kvm2` driver:** 6 vCPUs, 9216 MB RAM, 40 GB sparse `qcow2` disk. Running inside a dedicated VM isolates node CPU, memory, and disk from the host laptop (critical for safe stress testing).
- **CNI:** Calico (`--cni=calico`) so Kubernetes `NetworkPolicy` resources are actually enforced.
- **Addons:** `ingress` (ingress-nginx), `registry` (in-cluster container registry in `kube-system`), `metrics-server` (for `kubectl top` and the frontend HPA).

## 2. Namespaces & Security Boundaries

| Namespace | Workloads | Pod Security Admission | Resource Governance | NetworkPolicy |
|---|---|---|---|---|
| `app` | `backend` (1), `frontend` (2) | `enforce: restricted` | `LimitRange` + `ResourceQuota` | Default-deny ingress + explicit allows |
| `cicd` | Jenkins controller + ephemeral agent pods | `enforce: baseline`, `warn: restricted` | `LimitRange` + `ResourceQuota` (sized for controller + active agent) | — |
| `monitoring` | `kube-prometheus-stack` (Prometheus, Alertmanager, Grafana, Operator, exporters) | `enforce: privileged` | Per-component limits in Helm values | — |
| `logging` | `es-master`, `es-data`, Kibana, Fluent Bit, `es-exporter`, `es-setup` Job | `enforce: privileged` | Per-component limits (`Guaranteed` QoS on ES) | Default-deny ingress + explicit allows |
| `stress-tests` | On-demand alert test pods | `enforce: privileged` | Intentionally unconstrained (`BestEffort` for node memory test) | — |

## 3. Application Layer (`app`)

- **Backend (`manifests/backend/`):** FastAPI/uvicorn running as non-root `uid=1000` with `readOnlyRootFilesystem: true` (writable `/tmp` `emptyDir`) and all Linux capabilities dropped. Exposes `/health`, `/api/metrics` (JSON for the UI), and `/metrics` (Prometheus text format with custom counter `alchemy_metrics_served_total{responding_web_server}`).
- **Frontend (`manifests/frontend/`):** React static build served by nginx on port `8080` as non-root `uid=101`. Uses an init container (`wait-for-backend`) to ensure the backend is healthy before starting. Proxies only `/api/metrics` to `backend.app.svc.cluster.local:8080`, keeping Prometheus `/metrics` internal. Injects `metadata.name` into `WEB_SERVER_NAME` so each response proves load balancing across the 2 replicas.
- **Frontend Autoscaling (`manifests/autoscaling/frontend-hpa.yaml`):** an `autoscaling/v2` HorizontalPodAutoscaler scales the frontend between 2 and 5 replicas when average CPU exceeds 50% of the `20m` request (about `10m` per pod). `metrics-server` supplies pod CPU; `behavior.scaleDown.stabilizationWindowSeconds: 60` keeps the count from bouncing. The Deployment keeps `replicas: 2` for the starting count, then the HPA owns it.
- **Rollout Strategy:** `RollingUpdate` with `maxSurge: 1` and `maxUnavailable: 0` for zero-downtime deployments.

## 4. Storage Layer

- **Static Provisioning (`manifests/storage/jenkins-pv.yaml` + `manifests/cicd/jenkins-pvc.yaml`):** `5Gi`, `ReadWriteOnce`, `storageClassName: manual`, `persistentVolumeReclaimPolicy: Retain`, backed by `/data/jenkins-home` on the Minikube node so Jenkins history survives pod restarts and even PVC recreation.
- **Dynamic Provisioning (`standard` StorageClass, `k8s.io/minikube-hostpath`):** Used by Elasticsearch (`volumeClaimTemplates`, 2 × `5Gi`), Prometheus (`5Gi`), Grafana (`1Gi`), and Alertmanager (`1Gi`).
- **Access Modes:** All volumes use `ReadWriteOnce` (RWO) because every workload is a single-writer app on a single-node cluster.

## 5. CI/CD Pipeline (`cicd`)

- **Jenkins Controller:** Custom image (`cicd/jenkins/Dockerfile`) with pre-installed plugins and Configuration as Code (`manifests/cicd/jenkins-casc-configmap.yaml`) so the pipeline job and Kubernetes cloud agent config are declared in Git.
- **Least-Privilege RBAC (`manifests/cicd/rbac.yaml`):**
  - `jenkins` ServiceAccount: manages ephemeral agent pods in `cicd` only.
  - `jenkins-deployer` ServiceAccount (used by agent pods): can `get/list/watch/patch/update` Deployments, and has read-only (`get/list/watch`) access to ReplicaSets and Pods in `app` only — cannot read Secrets or touch other namespaces.
- **Build & Deploy Flow (`cicd/Jenkinsfile`):**
  1. `Checkout` (captures 7-char Git SHA)
  2. `Quality` (`ruff` + `pytest` in `python` container; `npm ci` + `npm run lint` in `node` container)
  3. `Build & Push` (separate `kaniko-backend` and `kaniko-frontend` containers push to `registry.kube-system.svc.cluster.local` without Docker-in-Docker or privileged mode)
  4. `Scan` (a `trivy` container runs `aquasec/trivy:0.77.0`: downloads the vulnerability DB once, then per image logs HIGH/CRITICAL findings and fails on any CRITICAL finding not accepted in `.trivyignore`, so Deploy never starts on a bad image)
  5. `Deploy` (`kubectl -n app set image`, `change-cause` annotation, `rollout status`)
  6. `Smoke` (6 requests through `ingress-nginx` verifying the new SHA and that both frontend replicas answer)
  7. `post { failure }`: automatic `kubectl -n app rollout undo` if Deploy or Smoke fails.

## 6. Observability (`monitoring` & `logging`)

- **Metrics (`monitoring`):** `kube-prometheus-stack` with Prometheus Operator watching `ServiceMonitor` and `PrometheusRule` CRDs across namespaces. Grafana loads 3 dashboards declaratively from ConfigMaps labeled `grafana_dashboard: "1"`.
- **Logs (`logging`):**
  - Elasticsearch: 2 StatefulSets (`es-master` with `master,data,ingest`; `es-data` with `data,ingest`) with equal CPU/memory requests and limits (`Guaranteed` QoS so they are evicted last under memory pressure).
  - `es-setup` Job configures a 7-day ILM policy (`logs-7d`) and index template (`number_of_replicas: 1`) for `k8s-logs-*` and `node-logs-*`.
  - Fluent Bit DaemonSet tails `/var/log/containers/*.log` (merging JSON app logs) and reads systemd journals (`kubelet.service`, `docker.service`) from `/run/log/journal`.
  - Kibana dashboards are exported to `manifests/logging/kibana/dashboards.ndjson` and imported automatically by `scripts/up.sh`.
