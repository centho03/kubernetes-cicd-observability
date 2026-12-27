# Design FAQ

Short answers to common questions about this project: how the Kubernetes pieces work, and why they are set up this way. Most answers link to the file that shows it, and many include a command to check it yourself.

All commands assume the `minikube` context: `kubectl config current-context` should print `minikube`.

---

## Index

Click a number to jump to its answer.

| # | Topic | # | Topic |
|---|---|---|---|
| [1](#1-kubernetes-architecture-components) | Kubernetes architecture components | [15](#15-access-modes-rwo-rox-rwx) | Access modes (RWO, ROX, RWX) |
| [2](#2-kubernetes-vs-traditional-vm-deployments) | Kubernetes vs traditional VM deployments | [16](#16-data-loss-when-pods-move-to-another-node) | Data loss when pods move to another node |
| [3](#3-purpose-and-benefits-of-namespaces) | Purpose and benefits of namespaces | [17](#17-choice-of-cicd-tool) | Choice of CI/CD tool |
| [4](#4-deployment-vs-statefulset) | Deployment vs StatefulSet | [18](#18-rolling-updates-failed-deployments-and-rollback) | Rolling updates, failed deployments and rollback |
| [5](#5-kubernetes-networking-model) | Kubernetes networking model | [19](#19-log-rotation-and-retention-in-efk) | Log rotation and retention in EFK |
| [6](#6-kube-proxy-and-service-load-balancing) | kube-proxy and Service load balancing | [20](#20-defining-alert-rules-and-routing-through-alertmanager) | Defining alert rules and routing through Alertmanager |
| [7](#7-kubernetes-operators) | Kubernetes Operators | [21](#21-rbac) | RBAC |
| [8](#8-minikube-limitations-vs-production) | Minikube limitations vs production | [22](#22-network-segmentation) | Network segmentation |
| [9](#9-probes-readiness-liveness-startup) | Probes (readiness, liveness, startup) | [23](#23-kubernetes-secrets-for-sensitive-data) | Kubernetes Secrets for sensitive data |
| [10](#10-resource-requests-and-limits-and-exceeding-memory) | Resource requests and limits, and exceeding memory | [24](#24-debugging-a-pod-in-crashloopbackoff) | Debugging a pod in CrashLoopBackOff |
| [11](#11-init-containers) | Init containers | [25](#25-pods-stuck-in-pending-due-to-insufficient-resources) | Pods stuck in Pending due to insufficient resources |
| [12](#12-network-policies) | Network policies | [26](#26-image-scanning-with-trivy-in-the-pipeline) | Image scanning with Trivy in the pipeline |
| [13](#13-clusterip-vs-nodeport-vs-loadbalancer) | ClusterIP vs NodePort vs LoadBalancer | [27](#27-hpa-and-the-frontend-deployment) | HPA and the frontend deployment |
| [14](#14-why-persistent-storage-matters) | Why persistent storage matters |  |  |

---

### 1. Kubernetes architecture components

- **API server:** the front door of the cluster. Every `kubectl` command, controller and kubelet talks only to it. It checks each request (authentication, RBAC, Pod Security, quotas) and saves the result in etcd.
- **etcd:** a key-value database that holds the whole cluster state, both desired and current. Only the API server talks to it. If you lose etcd, you lose the cluster.
- **Scheduler:** watches for pods that have no node yet and picks a node for each one, based on resource requests, taints and affinity. It only decides; it does not start anything.
- **Controller manager:** runs control loops. Each loop compares desired state with actual state and fixes the difference. Examples: Deployment → ReplicaSet → Pods, node health, endpoints.
- **kubelet:** an agent on every node. It gets pod specs from the API server, asks the container runtime to start the containers, runs the probes and reports status. It runs as a systemd service, not as a pod.

**Check:** `kubectl -n kube-system get pods` shows the API server, etcd, scheduler and controller manager as static pods.

### 2. Kubernetes vs traditional VM deployments

This project migrated an app that previously ran on 6 VirtualBox VMs.

- **Benefits:**
  - Desired state is declared in YAML and Helm values, so Git is the source of truth.
  - Self-healing: crashed containers are restarted and failed pods are replaced.
  - Rolling updates with zero downtime, plus one-command rollback.
  - Built-in service discovery and DNS.
  - Roughly half the RAM: about 6 GB in one Minikube VM, compared with about 11 GB across 6 VMs.
- **Drawbacks:**
  - More moving parts: CNI, Ingress, RBAC, Pod Security, CRDs and Operators.
  - Debugging goes through more layers.
  - Steeper learning curve, and more machinery than one small app strictly needs.

**Source:** [lessons-learned.md](lessons-learned.md), section 1.

### 3. Purpose and benefits of namespaces

A namespace is a boundary for names, RBAC permissions, ResourceQuotas, NetworkPolicies and Pod Security levels. This cluster has one per component:

| Namespace | Holds | Pod Security level |
|---|---|---|
| `app` | backend, frontend | `restricted` |
| `cicd` | Jenkins and its agent pods | `baseline` |
| `monitoring` | Prometheus, Alertmanager, Grafana | `privileged` (node-exporter reads host `/proc` and `/sys`) |
| `logging` | Elasticsearch, Kibana, Fluent Bit | `privileged` (Fluent Bit reads host log files) |
| `stress-tests` | alert test pods | `privileged` |

A namespace on its own is not a security wall. RBAC and NetworkPolicies turn it into one.

**Source:** [manifests/namespaces/namespaces.yaml](../manifests/namespaces/namespaces.yaml). Each namespace has a comment explaining its Pod Security level.

### 4. Deployment vs StatefulSet

- **Deployment:** pods are interchangeable, get random names and have no storage of their own. Used here for backend, frontend and Jenkins.
- **StatefulSet:** pods get stable names (`es-master-0`), start and stop in order, and **each pod gets its own PVC** from `volumeClaimTemplates`. That PVC follows the pod across restarts. Use it when identity and per-pod data matter, as in databases and clusters. Used here for Elasticsearch.

**Check:** `kubectl -n logging get sts,pvc` compared with `kubectl -n app get deploy,rs`.

### 5. Kubernetes networking model

- Every pod gets its own IP address. Any pod can reach any other pod directly, without NAT, even on another node.
- The CNI plugin (Calico here) assigns the IPs and routes traffic between nodes, using BGP, IP-in-IP or VXLAN.
- Containers in the same pod share one IP and talk to each other over `localhost`.
- A Service gives a stable virtual IP and DNS name in front of pods whose IPs change.

This is a single-node cluster, so cross-node routing can be explained here but not shown.

**Check:** `kubectl -n app get pods -o wide` shows each pod's IP.

### 6. kube-proxy and Service load balancing

kube-proxy runs on every node. It watches Services and their EndpointSlices, and writes iptables (or IPVS) rules so that traffic sent to a Service's ClusterIP is spread across the **ready** pods behind it. A pod that fails its readiness probe is removed from the endpoints and stops getting traffic.

Note: scraping kube-proxy **metrics** is disabled in `kube-prometheus-stack-values.yaml` because Minikube binds them to `127.0.0.1`. kube-proxy itself still runs normally.

**Check:** `kubectl -n app get endpoints frontend` lists both frontend pod IPs. Refreshing the app in the browser shows both pod names answering.

### 7. Kubernetes Operators

An Operator is a custom resource type (a CRD, CustomResourceDefinition) plus a controller that watches it and turns it into real configuration. It encodes the knowledge a human operator would otherwise apply by hand.

Example in this project: the **Prometheus Operator** watches `ServiceMonitor` and `PrometheusRule` objects and rewrites Prometheus's scrape config and rule files automatically. Adding monitoring for a new service means applying one small YAML file. Nobody edits `prometheus.yml` by hand.

**Source:** [manifests/backend/servicemonitor.yaml](../manifests/backend/servicemonitor.yaml) and [manifests/monitoring/alerts/cluster-alerts.yaml](../manifests/monitoring/alerts/cluster-alerts.yaml).
**Check:** `kubectl get servicemonitors,prometheusrules -A`

### 8. Minikube limitations vs production

| Area | Minikube | Production |
|---|---|---|
| Nodes | One node: no high availability, no rescheduling to another node | Several nodes and several control-plane replicas |
| Storage | `hostPath` volumes, pinned to the one node | CSI or network storage (EBS, Ceph, Longhorn) plus backups |
| External access | No cloud LoadBalancer; Ingress plus an `/etc/hosts` entry | Cloud LoadBalancer and real DNS |
| Control-plane metrics | etcd and kube-proxy bind to `127.0.0.1`, so they are not scraped | Scraped normally |
| Ingress controller | Minikube's `ingress-nginx` addon, retired upstream | A maintained controller (Traefik) or the Gateway API |
| Operations | Manual upgrades, no etcd backups | Managed upgrades and backups |

**Source:** [lessons-learned.md](lessons-learned.md), section 2.

### 9. Probes (readiness, liveness, startup)

From the backend manifest:

| Probe | Settings | What happens when it fails |
|---|---|---|
| `startupProbe` | `/health` every 3s, up to 10 failures (≈30s) | Gives uvicorn time to boot. The other two probes wait until this one passes. |
| `readinessProbe` | `/health` every 5s | The pod is removed from the Service endpoints and gets no traffic. It is **not** restarted. |
| `livenessProbe` | `/health` every 10s, 3 failures | The kubelet restarts the container. |

The frontend has readiness and liveness probes on `/`. nginx starts quickly, so it needs no startup probe.

**Source:** [manifests/backend/deployment.yaml](../manifests/backend/deployment.yaml) (probes with "why" comments) and [manifests/frontend/deployment.yaml](../manifests/frontend/deployment.yaml).

### 10. Resource requests and limits, and exceeding memory

- **Requests:** what the scheduler reserves on a node. They decide where a pod is placed.
- **Limits:** the hard cap.
  - Over the **CPU** limit: the container is **throttled** and keeps running.
  - Over the **memory** limit: the kernel kills it. Status `OOMKilled`, exit code **137**, then the kubelet restarts it.
- **QoS classes:**
  - Requests equal to limits gives `Guaranteed` QoS, so the pod is evicted last. Elasticsearch is set up this way.
  - No requests or limits gives `BestEffort`, so the pod is evicted first. The node-memory stress test pod is `BestEffort` on purpose.
- **Namespace level:** a `LimitRange` fills in defaults for containers that declare none. A `ResourceQuota` caps the total for the whole namespace.

**Source:** `resources:` in [manifests/backend/deployment.yaml](../manifests/backend/deployment.yaml) (requests 50m/128Mi, limits 250m/256Mi), and [manifests/security/app-quotas.yaml](../manifests/security/app-quotas.yaml).

### 11. Init containers

Init containers run to completion, one after another, before the main containers start. This project has two real examples:

- **`wait-for-backend` (frontend):** loops on `backend:8080/health` until it answers. **Problem solved:** on a cold start nginx would otherwise start serving 502 errors before the backend was ready.
- **`fix-permissions` (Jenkins):** the hostPath volume starts out owned by root. This container runs as root once to `chown 1000:1000`, and Jenkins itself then runs as non-root.

**Source:** `initContainers:` in [manifests/frontend/deployment.yaml](../manifests/frontend/deployment.yaml) and [manifests/cicd/jenkins.yaml](../manifests/cicd/jenkins.yaml).

### 12. Network policies

Calico enforces NetworkPolicies on this cluster. The pattern is **default-deny ingress, then explicit allows**:

- **`app`:**
  - ingress-nginx → frontend:8080
  - frontend → backend:8080
  - `monitoring` → backend:8080 (Prometheus scraping)
- **`logging`:**
  - Elasticsearch `:9200` only from `logging` pods
  - `:9300` only between Elasticsearch nodes
  - Kibana `:5601` only from ingress-nginx
  - Fluent Bit and exporter metrics only from `monitoring`

**Security considerations:**
- These policies cover ingress only. With no egress rules, a compromised pod could still make outbound calls.
- The production fix is default-deny egress, then allow DNS and specific destinations.

**Source:** [manifests/security/app-networkpolicies.yaml](../manifests/security/app-networkpolicies.yaml) and [manifests/security/logging-networkpolicies.yaml](../manifests/security/logging-networkpolicies.yaml).
**Check:** `kubectl -n default run np-test --rm -it --image=busybox:1.36 --restart=Never -- wget -qO- -T 3 http://backend.app:8080/health`. This times out because the backend only accepts traffic from the frontend and from monitoring.

### 13. ClusterIP vs NodePort vs LoadBalancer

| Type | What it does |
|---|---|
| `ClusterIP` | A virtual IP reachable only inside the cluster. |
| `NodePort` | Opens a port (30000–32767) on every node. |
| `LoadBalancer` | Asks a cloud provider for an external load balancer. Minikube needs `minikube tunnel` for this. |

**Choice made:** every Service here is `ClusterIP`, behind one Ingress. That gives one entry point with host-based routing (`app.`, `grafana.`, `kibana.`, ... `k8s-observability.test`), and nothing else is exposed on the node.

**Source:** [manifests/frontend/service.yaml](../manifests/frontend/service.yaml) and [manifests/backend/service.yaml](../manifests/backend/service.yaml).

### 14. Why persistent storage matters

A container's filesystem disappears with the pod. Jenkins job history, the Prometheus time-series database and the Elasticsearch indices all have to survive restarts and redeploys, so each one sits on a PersistentVolume.

### 15. Access modes (RWO, ROX, RWX)

| Mode | Meaning |
|---|---|
| `ReadWriteOnce` (RWO) | Read-write, mounted by one node |
| `ReadOnlyMany` (ROX) | Read-only, mounted by many nodes |
| `ReadWriteMany` (RWX) | Read-write, mounted by many nodes. Needs shared storage such as NFS, CephFS or EFS. |

**Choice made:** every volume here is RWO. Each volume has exactly one writer: one Jenkins, one Prometheus, and one Elasticsearch node per PVC. That is also why Jenkins uses `strategy: Recreate`: an RWO volume can't be mounted by the old and new pod at the same time.

**Source:** [manifests/storage/jenkins-pv.yaml](../manifests/storage/jenkins-pv.yaml) and `strategy:` in [manifests/cicd/jenkins.yaml](../manifests/cicd/jenkins.yaml).

### 16. Data loss when pods move to another node

With `hostPath` storage the data stays on the old node, so a pod rescheduled elsewhere starts with an empty disk. Ways to handle it:

- **Network or CSI storage** that detaches and reattaches to the new node (EBS, Ceph, Longhorn).
- **App-level replication:** Elasticsearch keeps `number_of_replicas: 1`, so a copy of every shard lives on another ES node.
- **`Retain` reclaim policy**, so data is not deleted when a PVC is removed. Used on `jenkins-pv`.
- **Backups and snapshots:** Elasticsearch snapshots, Velero.
- **Node affinity**, if the data must stay on local disk.

### 17. Choice of CI/CD tool

Jenkins, running in the `cicd` namespace. Reasons:

- It was already used in the original VM project, so the migration compares like with like.
- It is configured as code: Jenkins Configuration as Code (JCasC) in a ConfigMap, plus a `Jenkinsfile`, both in Git.
- Its Kubernetes plugin starts a **throwaway agent pod per build**, with python, node, 2× Kaniko and kubectl containers.
- Kaniko builds images without a Docker daemon or privileged mode.

**Trade-off:** Jenkins is heavy (the JVM uses about 1 GB). Lighter Kubernetes-native options are Tekton or Argo Workflows; a GitOps approach would use Argo CD.

**Source:** [cicd/Jenkinsfile](../cicd/Jenkinsfile) and [manifests/cicd/jenkins-casc-configmap.yaml](../manifests/cicd/jenkins-casc-configmap.yaml).

### 18. Rolling updates, failed deployments and rollback

- Both app Deployments use `RollingUpdate` with `maxSurge: 1, maxUnavailable: 0`. A new pod must pass its readiness probe before an old pod is removed, so a broken image never becomes ready and the old pods keep serving.
- The pipeline runs `kubectl rollout status --timeout=120s`. If that or the smoke test fails, `post { failure }` runs `kubectl rollout undo` automatically.
- A `kubernetes.io/change-cause` annotation (build number and Git SHA) makes `kubectl rollout history` readable.

**Source:** `strategy:` in [manifests/backend/deployment.yaml](../manifests/backend/deployment.yaml), and the `Deploy` stage and `post` block in [cicd/Jenkinsfile](../cicd/Jenkinsfile).
**Try it:** run the Jenkins job with `BREAK_DEPLOY=true`.

### 19. Log rotation and retention in EFK

Several layers stop logs from filling the disk:

1. **Node level:** the container runtime rotates container log files on the node. Minikube uses Docker through cri-dockerd, so Docker's log settings apply. Check them with `minikube ssh -- cat /etc/docker/daemon.json`.
2. **Fluent Bit:**
   - `Mem_Buf_Limit 5MB` per input caps memory use.
   - `Retry_Limit 5` stops endless retries.
   - A position database (`DB`) means a restart does not re-read old logs.
3. **Elasticsearch ILM (Index Lifecycle Management):**
   - The `logs-7d` policy deletes indices older than 7 days.
   - An index template applies the policy automatically to every `k8s-logs-*` and `node-logs-*` index.
4. **Elasticsearch disk watermarks** (defaults):
   - 85%: no new shards are placed.
   - 90%: shards are moved away.
   - 95%: indices become read-only.
5. **Alerts:** `NodeLowDisk` (< 20% free) and `ElasticsearchNotGreen` warn before it becomes a problem.

**Source:** [manifests/logging/es-setup-job.yaml](../manifests/logging/es-setup-job.yaml) (ILM policy and index template) and [manifests/logging/fluent-bit-values.yaml](../manifests/logging/fluent-bit-values.yaml).
**Check:** `kubectl -n logging exec es-master-0 -- curl -s localhost:9200/_ilm/policy/logs-7d?pretty`

### 20. Defining alert rules and routing through Alertmanager

1. **Rule:** each alert is a `PrometheusRule` with a PromQL `expr` and a `for` duration. Short spikes don't fire.
2. **Prometheus** evaluates the rules every 30s. An alert goes Pending, then Firing once `for` has passed, then it is sent to Alertmanager.
3. **Alertmanager** groups, throttles and routes it:
   - `group_by: [alertname, namespace]`: related alerts arrive as one message.
   - `group_wait 30s`, `group_interval 5m`, `repeat_interval 4h` (1h for critical).
   - `severity="critical"` goes to a separate Discord webhook, with `group_wait 10s`.
4. **Receiver:** the Discord webhook URL is read from a **file** mounted from a Secret (`webhook_url_file`), so it never appears in Git.

**Inhibition:** an inhibit rule mutes `warning` alerts while a `critical` alert with the same `alertname` and `namespace` is firing. No current alert exists at both severities, so this rule is a safety net for future paired alerts and doesn't trigger today.

**Source:** [manifests/monitoring/alerts/cluster-alerts.yaml](../manifests/monitoring/alerts/cluster-alerts.yaml) (rules), the `alertmanager:` section of [manifests/monitoring/kube-prometheus-stack-values.yaml](../manifests/monitoring/kube-prometheus-stack-values.yaml) (routing), and [alerting.md](alerting.md).

### 21. RBAC

Each identity gets only what it needs (least privilege):

- **`jenkins` ServiceAccount:** create and delete pods, plus exec and logs, in `cicd` only. That is enough to run build agents.
- **`jenkins-deployer` ServiceAccount**, used by the agent pods:
  - A Role **in `app`**, bound across namespaces.
  - It can patch Deployments and read ReplicaSets and Pods.
  - No Secrets, no other namespaces, no cluster-wide rights.
- **App pods:** `automountServiceAccountToken: false`. They never call the API, so there is no token to steal.

**Source:** [manifests/cicd/rbac.yaml](../manifests/cicd/rbac.yaml).
**Check:**
```bash
kubectl auth can-i patch deployments -n app        --as=system:serviceaccount:cicd:jenkins-deployer   # yes
kubectl auth can-i patch deployments -n monitoring --as=system:serviceaccount:cicd:jenkins-deployer   # no
kubectl auth can-i get secrets -n cicd             --as=system:serviceaccount:cicd:jenkins-deployer   # no
```

### 22. Network segmentation

Segmentation has two layers:

- **Namespaces** split the cluster into zones: app, CI/CD, monitoring, logging and tests.
- **NetworkPolicies** apply default-deny ingress in `app` and `logging`, then allow only the arrows in the architecture diagram.

Example: nothing outside `logging` can reach Elasticsearch directly. Kibana is reachable only through the Ingress controller. Details and a test command are in question 12.

### 23. Kubernetes Secrets for sensitive data

- A Secret is stored **base64-encoded, which is encoding, not encryption**. Its protection comes from RBAC and from never committing it to Git.
- In production you would add encryption at rest, or a tool such as Sealed Secrets, SOPS or Vault.
- Here, all 4 Secrets are created by [scripts/create-secrets.sh](../scripts/create-secrets.sh), which reads each value as hidden input. The values are never written to disk or to Git.

### 24. Debugging a pod in CrashLoopBackOff

1. `kubectl get pods`: RESTARTS keeps climbing and the status is `CrashLoopBackOff`.
2. `kubectl describe pod <pod>`: check `Last State: Terminated`, the **exit code** and the reason. Events show the back-off growing (10s, 20s, 40s, up to 5 min).
3. `kubectl logs <pod> --previous`: the output of the run that crashed.
4. Fix based on the cause:
   - Exit 1: application error, such as bad config or a missing env var or Secret.
   - Exit 137: killed. For `OOMKilled`, raise the memory limit or fix the leak.
   - Exit 143: SIGTERM.
   - Also check for a liveness probe that is too strict.

**Try it:** the pod-restart alert test in [alerting.md](alerting.md) creates one.

### 25. Pods stuck in Pending due to insufficient resources

1. `kubectl describe pod <pod>`: Events show `FailedScheduling: 0/1 nodes are available: 1 Insufficient cpu`.
2. `kubectl describe node` (the *Allocated resources* section) and `kubectl top nodes`: see what is already reserved.
3. Fix: lower the pod's requests, free up capacity, or add a node (for example with a cluster autoscaler).

Other causes of Pending: an unbound PVC, taints, or a nodeSelector that matches no node. A quota block looks different: the pod is never created, and a `FailedCreate` event appears on the ReplicaSet.

**Try it:** the Pending alert test in [alerting.md](alerting.md) creates one.

### 26. Image scanning with Trivy in the pipeline

**Purpose:** catch known vulnerabilities (CVEs) in the images *before* they run in the cluster. Kaniko builds the images, Trivy checks every OS package and library in them against a vulnerability database, and a bad image never reaches Deploy.

**Process** (the `Scan` stage, between `Build & Push` and `Deploy`):

1. A `trivy` container (`aquasec/trivy:0.77.0`) runs in the same throwaway agent pod as the other build tools.
2. It downloads the vulnerability database once, then reuses it for all four scans (`--skip-db-update`).
3. For each image (backend and frontend, tagged with the Git SHA), it pulls the image straight from the in-cluster registry (`--image-src remote`; `--insecure` because that registry is plain HTTP) and runs two scans:
   - **Report:** `--severity HIGH,CRITICAL --exit-code 0` lists the findings in the build log but never fails the build.
   - **Gate:** `--severity CRITICAL --exit-code 1` fails the stage on any CRITICAL finding that is not accepted in `.trivyignore`.
4. If the gate fails, the pipeline stops. Deploy never starts, so nothing has to be rolled back, and the running version stays live.

**Why scan the built image and not only the code:** most CVEs come from the base image (Alpine, Debian, nginx) and not from our own code. Scanning the exact image that will run, by its SHA tag, also guarantees that what was scanned is what gets deployed.

**Accepting a finding:** add the CVE ID to [.trivyignore](../.trivyignore), with a comment that says why it is accepted and when to check it again. The file is empty right now: both images have 0 CRITICAL findings. Their HIGH findings (in base-image packages such as curl, musl and busybox) show up in the log, and the fix is to update the base image.

**Trade-offs:** the database download adds time and network use to every build (a cache volume would fix that). Blocking on HIGH as well would be stricter, but it would block most builds on base-image issues we can't fix ourselves.

**Source:** the `trivy` container and the `Scan` stage in [cicd/Jenkinsfile](../cicd/Jenkinsfile).
**Check:** the `Scan` stage output in the Jenkins build log.

### 27. HPA and the frontend deployment

A HorizontalPodAutoscaler (HPA) changes the number of replicas of a Deployment based on a metric.

- **Target:** the `frontend` Deployment, with `minReplicas: 2` and `maxReplicas: 5`.
- **Metric:** CPU at `averageUtilization: 50`. This is a percentage of the container's CPU **request** (20m), so the HPA adds pods when the average pod uses more than about 10m. The init container doesn't count.
- **How it works:** `metrics-server` collects the CPU use of each pod from the kubelets. About every 15 s, the HPA controller computes `desired = ceil(current × currentUsage / target)` and sets `spec.replicas` on the Deployment. The ReplicaSet then creates or removes pods, and the frontend Service sends traffic to the new pods as soon as they pass their readiness probe.
- **Scale-down:** `behavior.scaleDown.stabilizationWindowSeconds: 60` (the default is 300) waits for 60 s of low load before it removes pods. This stops the replica count from bouncing up and down.
- **Interaction with `replicas: 2`:** the Deployment still says `replicas: 2`, so the app starts with 2 replicas. After that the HPA owns the count. Running `kubectl apply` on the Deployment resets it to 2 for a moment, and then the HPA corrects it. In production you would remove `replicas` from the manifest once an HPA manages it.
- **Limits:** 5 frontend pods plus 1 backend pod stay under the `app` ResourceQuota (`pods: 10`), and every new pod gets the same requests and limits as the first two.

**Source:** [manifests/autoscaling/frontend-hpa.yaml](../manifests/autoscaling/frontend-hpa.yaml).
**Try it:** start 3 busybox pods that loop `wget` through the Ingress, and watch `kubectl get hpa -n app -w`. The replicas go from 2 to 5 in about 1 minute, and back to 2 about 2–3 minutes after the load pods are deleted.
