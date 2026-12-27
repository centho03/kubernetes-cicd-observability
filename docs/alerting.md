# Alerting & Test Runbook

## 1. Alert Flow

```text
Prometheus (evaluates PrometheusRule every 30s)
  └─► Pending (waits for `for` duration to avoid transient spikes)
        └─► Firing ─► Alertmanager
                        ├─ Groups by [alertname, namespace]
                        ├─ Waits: group_wait (30s warning / 10s critical)
                        ├─ Inhibits: critical suppresses warning for same alertname + namespace
                        ├─ Throttles: group_interval (5m), repeat_interval (4h warning / 1h critical)
                        └─► Discord receiver (webhook URL mounted from Secret `monitoring/alertmanager-discord`)
```

- Alert rules live in `manifests/monitoring/alerts/cluster-alerts.yaml` (`PrometheusRule`).
- Alertmanager routing, receivers, and `inhibit_rules` live in `manifests/monitoring/kube-prometheus-stack-values.yaml`.
- The Discord webhook URL is mounted as a file via `alertmanagerSpec.secrets: [alertmanager-discord]` and referenced with `webhook_url_file` so no webhook URL ever appears in Git.

## 2. Configured Alerts

| Alert | Condition | `for` | Severity |
|---|---|---|---|
| `NodeHighCPU` | Node CPU usage > 80% | `5m` | `warning` |
| `NodeLowDisk` | Minimum free space across ext4/xfs mounts < 20% | `1m` | `critical` |
| `NodeHighMemory` | Node memory usage > 90% | `5m` | `warning` |
| `PodFrequentRestarts` | Container restarts > 3 in 15m | `0m` | `warning` |
| `ContainerMemoryNearLimit` | Working set > 80% of container memory limit | `1m` | `warning` |
| `PodPendingTooLong` | Pod phase is `Pending` | `5m` | `warning` |
| `KubeAPIServerDown` | `absent(up{job="apiserver"} == 1)` | `1m` | `critical` |
| `ElasticsearchNotGreen` | ES cluster health is `yellow` or `red` | `1m` | `critical` |
| `FluentBitOutputErrors` | Output errors or failed retries > 0 in 5m | `1m` | `warning` |
| `FluentBitNoContainerLogs` | `tail.*` input record rate == 0 over 5m (catches wrong log path) | `5m` | `warning` |

## 3. Review-Safe Test Runbook

All load runs **inside the Minikube VM** (in namespace `stress-tests` or via `minikube ssh`), never on the host laptop. Run one heavy test at a time and clean up after each. After each cleanup, check that the alert is gone from `http://prometheus.k8s-observability.test/alerts` before moving on.

1. **PodFrequentRestarts + grouping/throttling:**
   - Start two crashing pods in `stress-tests` (`sleep 10; exit 1`).
   - Fires after ~3–4 min (4th restart); Discord receives **one** grouped message, not two.
   - Cleanup: `kubectl -n stress-tests delete pod ...`
2. **PodPendingTooLong** *(can run alongside test 1)*:
   - `kubectl apply -f tests/alerts/insufficient-resources-pod.yaml` (requests `20` CPUs on a 6-vCPU node).
   - Fires after ~5.5 min. Cleanup: `kubectl delete -f tests/alerts/insufficient-resources-pod.yaml`.
3. **ContainerMemoryNearLimit:**
   - Apply `tests/alerts/container-memory-stress.yaml` (`limits.memory: 512Mi`, allocates `430M` ≈ 84–88% including `stress-ng` overhead, with `--vm-hang 5` to avoid burning CPU).
   - Fires after ~1.5 min. Cleanup: `kubectl delete -f tests/alerts/container-memory-stress.yaml`.
4. **NodeHighCPU:**
   - Apply CPU stress pod (`nice -n 19 stress-ng --cpu 6 --cpu-load 88 --timeout 420s`). Low priority keeps the API server and Prometheus responsive.
   - Fires after ~5.5 min; stops automatically.
5. **NodeHighMemory:**
   - Check `minikube ssh -- free -m` and allocate `A - 0.07*T` MB in a **BestEffort** pod (no requests/limits) with `--vm-hang 5` so the stress pod is evicted first if RAM runs tight, never Elasticsearch (`Guaranteed`).
   - Fires after ~5.5 min; stops automatically.
6. **NodeLowDisk:**
   - Copy and run `tests/alerts/fill-disk.sh` inside the VM (`fallocate` to ~18% free — below 20% alert, above ES's 85% watermark and kubelet's 10–15% eviction threshold).
   - Fires after ~1.5 min. Cleanup: `minikube ssh -- sudo rm <mount>/large_file.img`.
7. **ElasticsearchNotGreen:**
   - `kubectl -n logging scale statefulset es-data --replicas=0` -> cluster turns `yellow`, fires after ~1.5 min.
   - Cleanup: scale back to `--replicas=1` and wait for `green`.
8. **FluentBitOutputErrors / FluentBitNoContainerLogs:**
   - **Output errors (`FluentBitOutputErrors`, fires after ~2 min):**
     `helm upgrade fluent-bit fluent/fluent-bit -n logging --version 0.59.0 -f manifests/logging/fluent-bit-values.yaml -f tests/alerts/fluent-bit-broken-values.yaml`
   - **Wrong log path / silence (`FluentBitNoContainerLogs`, fires after ~6 min):**
     `helm upgrade fluent-bit fluent/fluent-bit -n logging --version 0.59.0 -f manifests/logging/fluent-bit-values.yaml -f tests/alerts/fluent-bit-wrong-path-values.yaml`
   - **Cleanup:**
     `helm upgrade fluent-bit fluent/fluent-bit -n logging --version 0.59.0 -f manifests/logging/fluent-bit-values.yaml`
9. **KubeAPIServerDown (run last):**
   - Inside `minikube ssh`, schedule automatic recovery first with `systemd-run --on-active=240`, then move `/etc/kubernetes/manifests/kube-apiserver.yaml` aside.
   - `kubectl` stops responding while Ingress + Prometheus + Alertmanager keep running and notify Discord after ~2 min.
   - Recovers automatically after 4 min (`kubectl get --raw /readyz`).
