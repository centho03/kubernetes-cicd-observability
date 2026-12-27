# Lessons Learned

## 1. Kubernetes vs Traditional VMs (Previous VM Lab Comparison)

- **What improved:** Declarative YAML/Helm state, self-healing pods, zero-downtime rolling updates (`maxUnavailable: 0`) with one-command `rollout undo`, native service discovery, and roughly half the RAM footprint (~6 GB in one Minikube VM vs ~11 GB across 6 VirtualBox VMs).
- **What got harder:** More moving parts (CNI, Ingress, RBAC, Pod Security, CRDs/Operators), steeper debugging surface (`describe`, `events`, `logs --previous`), and stricter boundaries around networking and permissions.

## 2. Minikube Limitations vs Production

- **Single node:** No real high availability or cross-node pod rescheduling; `hostPath` volumes stay pinned to one node (production uses CSI/network storage such as EBS, Ceph, or Longhorn plus backups).
- **Networking & Ingress:** No cloud `LoadBalancer`; Minikube's `ingress` addon uses `ingress-nginx` (retired upstream — production should use a maintained Ingress controller like Traefik or migrate to Gateway API).
- **Control-plane metrics:** `etcd` and `kube-proxy` bind to `127.0.0.1` in Minikube, so scraping them is disabled in `kube-prometheus-stack-values.yaml`.

## 3. Concrete Pitfalls Solved

1. **App `/metrics` path collision:** Infrastructure Insight originally served UI JSON at `/metrics` and Prometheus text at `/prometheus`. Swapping them to `/api/metrics` (JSON, proxied by nginx) and `/metrics` (Prometheus text, internal only) aligned with Kubernetes conventions and prevented leaking internal metrics externally.
2. **Non-root frontend under `restricted` PSA:** nginx's default image runs its master process as root on port 80. Moving to port `8080`, `chown`-ing runtime directories (`/run/nginx`, `/etc/nginx/http.d`, `/var/lib/nginx/tmp`), and setting numeric `USER 101` allowed the entire `app` namespace to enforce `pod-security.kubernetes.io/enforce: restricted`.
3. **Why `cicd` stays on `baseline` PSA:** Running `kubectl label --dry-run=server --overwrite ns cicd pod-security.kubernetes.io/enforce=restricted` confirmed two legitimate exceptions: Jenkins' `fix-permissions` init container needs `uid=0` to `chown` the hostPath PV, and Kaniko needs root inside its container to unpack layers.
4. **Kaniko `--cleanup` and container isolation:** Passing `--cleanup` to Kaniko wipes `/workspace` and breaks subsequent Jenkins steps. Using one dedicated Kaniko container per image (`kaniko-backend`, `kaniko-frontend`) without `--cleanup` keeps builds clean and non-privileged.
5. **Sizing `ResourceQuota` in `cicd`:** `ResourceQuota` sums declared *limits* across pods, not actual usage — and when limits are quota-tracked, every container (including Jenkins' auto-injected `jnlp` container) must have limits. Pairing a `LimitRange` with an `8Gi` / `7` CPU quota prevents agent pods from hanging with `exceeded quota`.
6. **Minikube systemd journal path:** Minikube stores systemd journals in `/run/log/journal` rather than `/var/log/journal`, so Fluent Bit needed an explicit read-only `hostPath` mount for `/run/log/journal`.
7. **Elasticsearch `Guaranteed` QoS & NetworkPolicy port `9300`:** Setting equal CPU and memory requests/limits on `es-master` and `es-data` gives them `Guaranteed` QoS so they survive memory stress tests. Locking down `logging` with default-deny NetworkPolicies also required allowing TCP `9300` between ES pods (in addition to `9200` for clients) so cluster discovery stays green.
8. **Rebuild-from-nothing ordering:** Testing `minikube delete` -> `./scripts/up.sh` exposed two ordering rules: `kube-prometheus-stack` must install *before* `ServiceMonitor`/`PrometheusRule` manifests (so the CRDs exist), and `es-setup` must wait for Elasticsearch StatefulSets to be ready (and delete any previous immutable Job first).
9. **Elasticsearch `OOMKilled` at its memory limit:** `es-master-0` was killed (exit code `137`) with a `384m` heap and an `896Mi` limit. The heap is only part of the JVM's memory, and the process used about 830 MB on its own, so even a `kubectl exec ... curl` inside the container could push it over. The limit is now `1152Mi`. Health checks from outside the container (`kubectl get --raw`, or the exporter's metrics) add no memory to it.
10. **A test config left running:** after a wrong-log-path alert test, Fluent Bit kept the broken config for about 21 hours and collected no container logs. Every pod was `Running` and there were no output errors; only `FluentBitNoContainerLogs` showed the problem. After a test, confirm that the alert has resolved, not just that the cleanup command ran.
11. **Same log field, different types:** the backend logs `"status": 200`, while another pod logs `"status": "ok"`. Elasticsearch fixes a field's type from the first log it sees in each daily index, so it rejected the mismatched records and Fluent Bit dropped them after its retries. The index template now sets `status` and `duration` as numbers and uses `ignore_malformed`, which stores a mismatched log and only skips indexing the bad field.
12. **A new Jenkins job that was on disk but not in Jenkins:** after a rename, Configuration as Code wrote the new job's `config.xml` during startup, but the job returned `404` and never polled Git. Restarting Jenkins once more loaded it from disk. Check the job list in Jenkins itself, not just the files in `/var/jenkins_home/jobs`.
