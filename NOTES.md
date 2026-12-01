# Notes

## Phase 1 — Where Kubernetes metrics come from

Cluster: kind `obslab` on Kubernetes v1.37.0 (Docker Desktop, 10 CPUs, ~8 GB). Recreate with `make up`; resample with `make capture`. Every quoted line below is real output from [`raw/`](raw/), captured 2026-12-01.

### Who owns what

| Source | Answers | How I reached it | Series | One real line |
| --- | --- | --- | --- | --- |
| **cAdvisor** (inside the kubelet) | What is each container actually *using*? | `kubectl get --raw /api/v1/nodes/obslab-worker2/proxy/metrics/cadvisor` | 1,710 | `container_memory_working_set_bytes{container="podinfo",…,namespace="obslab",pod="podinfo-c6497595d-2bk99"} 3.0359552e+07` |
| **kubelet** | How is the node agent doing: Pods running, start latency, volumes? | `…/proxy/metrics` | 1,970 | `kubelet_running_pods 5` |
| **kubelet resource endpoint** | Just CPU and memory per container, node, and Pod: what metrics-server reads | `…/proxy/metrics/resource` | 44 | `container_cpu_usage_seconds_total{container="podinfo",namespace="obslab",pod="podinfo-c6497595d-2bk99"} 0.739756` |
| **kube-state-metrics** | What does the API *say*: desired and available replicas, phases, requests, conditions | port-forward to the Service on :8080 | 1,232 | `kube_node_status_condition{node="obslab-worker",condition="MemoryPressure",status="false"} 1` |
| **node-exporter** | The host: CPU modes, memory, filesystems, load | port-forward to the DaemonSet Pod on :9100 | 1,547 | `node_memory_MemAvailable_bytes 6.297509888e+09` |
| **kube-apiserver** | API latency, request volume and errors, in-flight load | `kubectl get --raw /metrics` | **26,665** | `apiserver_current_inflight_requests{request_kind="mutating"} 1` |
| **kube-scheduler** | Pending queue, scheduling attempts and latency | `curl https://127.0.0.1:10259/metrics` from inside the control-plane node, with a token | 2,706 | `scheduler_schedule_attempts_total{profile="default-scheduler",result="unschedulable"} 5` |
| **kube-controller-manager** | Controller work queues | `https://127.0.0.1:10257/metrics`, same way | 3,898 | `workqueue_depth{name="ClusterRoleAggregator"} 0` |
| **etcd** | Disk sync and commit latency, leadership | `http://127.0.0.1:2381/metrics` from inside the control-plane node | 1,673 | `etcd_server_has_leader 1` |
| **kube-proxy** | How long rule syncs take | `http://127.0.0.1:10249/metrics` | 817 | `kubeproxy_sync_proxy_rules_duration_seconds_count{ip_family="IPv4"} 15` |
| **CoreDNS** | DNS query volume, response codes, latency | `http://<pod-ip>:9153/metrics` | 168 | `coredns_dns_responses_total{plugin="errors",rcode="NXDOMAIN",…} 1` |
| **The app (podinfo)** | Requests by path and status, latency, Go runtime | port-forward to one Pod on :9797 | 135 | `http_requests_total{status="500"} 3` |

Series counts are from [`raw/SERIES-COUNTS.md`](raw/SERIES-COUNTS.md). Together that's about **42,500 series from the endpoints I sampled (counting the per-node sources on just one node) on a tiny idle cluster, before any app metric matters**. The API server alone is 63% of it, mostly from `apiserver_request_duration_seconds_bucket` multiplied across verb × resource × scope × bucket.

### What I learned from the raw output

**1. Counters, gauges, and histograms look different on the wire.**
- `http_requests_total{status="500"} 3` is a counter: a running total since the process started, useless on its own until wrapped in `rate()`.
- `go_goroutines 13` and `kubelet_running_pods 5` are gauges: the value right now.
- `etcd_disk_wal_fsync_duration_seconds` is a histogram, exposed as three series families: `_bucket{le="…"}` (cumulative counts: 761 fsyncs ≤ 1 ms, 898 ≤ 2 ms, 957 ≤ 4 ms of 987 total), `_sum`, and `_count`. Average latency is `_sum / _count`, here 1.33 s / 987 ≈ 1.3 ms, and quantiles come from the buckets. No summaries appeared anywhere, which fits the "prefer histograms" advice.

**2. Working set and usage really are different numbers.** For the root cgroup on `obslab-worker2`:

```
container_memory_usage_bytes{container="",id="/",…}        6.47061504e+08   (647 MB)
container_memory_working_set_bytes{container="",id="/",…}  2.97746432e+08   (298 MB)
```

More than half of "usage" is reclaimable page cache. Eviction and the OOM killer act on the working set, so alerting on usage would page for memory the kernel can take back for free. For the podinfo containers the two values are almost identical (30.40 MB vs 30.36 MB) because a small Go service barely touches the page cache, so the gap shows up on nodes and I/O-heavy containers, not everywhere.

**3. cAdvisor reports the cgroup tree, not just containers.** The first lines of every cAdvisor metric have `container=""`, `pod=""` and an `id` like `/kubelet.slice/kubelet-kubepods.slice/kubelet-kubepods-besteffort.slice`. These are node, QoS-class, and Pod-level cgroups (14 of them for `working_set` on this node alone). Summing without `container!=""` double- or triple-counts everything. That's why every query in the plan carries that filter. The `id` and `name` labels hold cgroup paths and container IDs that change on every restart, which is a cardinality hazard Phase 2 should drop with metric relabeling.

**4. metrics-server is a thin slice of the kubelet.** `/metrics/resource` has 44 series: CPU and working-set memory per container, Pod, and node, nothing else. metrics-server scrapes that endpoint, keeps only the latest point, and serves it as `metrics.k8s.io`. That's why `kubectl top` can't answer "what was memory an hour ago?". One surprise: metrics-server v0.9.0 registers only **`metrics.k8s.io/v1beta1`** (`kubectl get apiservice` shows no `v1.metrics.k8s.io`), so the API being GA in v1.37 hasn't reached this release of the server yet.

**5. kube-state-metrics describes intent; cAdvisor describes reality.** `kube_deployment_spec_replicas` and `kube_deployment_status_replicas_available` come straight from Deployment objects, and `kube_pod_container_resource_requests{…,resource="cpu",unit="core"} 0.1` is just the manifest's `requests.cpu: 100m`. None of it is measured. Joining "requested 0.1 cores" (KSM) to "using X cores" (cAdvisor) on `namespace`/`pod`/`container` is the Phase 3 vector-matching exercise.

**6. On kind, every node is the same machine.** node-exporter reported `node_memory_MemTotal_bytes 8.319438848e+09` on a worker. That's the whole Docker Desktop VM, and every kind node reports the same, along with the same 1 TB `/dev/vda1`. Node-level saturation numbers here are about the laptop, not a node. Keep this in mind before trusting any capacity dashboard in this lab.

**7. Control-plane components bind to 127.0.0.1, and their metrics need authorization.** From outside the control-plane node container, the scheduler (`:10259`), controller manager (`:10257`), etcd (`:2381`), and kube-proxy (`:10249`) are unreachable. That's the kubeadm default that Phase 2 has to patch. The scheduler and controller manager also serve HTTPS and refuse anonymous `/metrics`. I created a `metrics-reader` ServiceAccount bound to the built-in **`system:monitoring`** ClusterRole ([`manifests/metrics-reader.yaml`](manifests/metrics-reader.yaml)), which allows GET on `/metrics`, `/healthz`, `/livez`, `/readyz` and `nodes/metrics` and nothing else, and passed a 10-minute token from `kubectl create token`. etcd and kube-proxy metrics are plain HTTP with no auth, so that loopback-only binding is their only protection.

**8. The scheduler remembers cluster startup.** `scheduler_schedule_attempts_total{result="unschedulable"} 5` on a healthy cluster: during bootstrap, Pods like CoreDNS were tried before any node was Ready and untainted. A counter like this needs `rate()` or `increase()` over a window to mean "unschedulable *now*". The raw value is history.

**9. podinfo's labels are designed for low cardinality.** The histogram uses `path="delay"` and `path="healthz"`: route names, not raw URLs. My request to `/delay/1` didn't create a `path="/delay/1"` series. Its `http_requests_total` carries only `status`, so it's cheap for counting errors, while the histogram carries `method`, `path` and `status` for latency breakdowns. It's a good model for my own services.

**10. Default scheduling doesn't spread replicas.** Both podinfo Pods landed on `obslab-worker2`. Nothing in the chart asks for spreading, and the scheduler's default scoring didn't separate them. Per-node metrics will show one hot worker and one idle one. Worth remembering when a dashboard looks lopsided; topology spread constraints fix it.

### Questions to carry into Phase 2

- Which of these ~42,500 series does kube-prometheus-stack scrape by default, and which does it drop?
- What's the cleanest kind `kubeadmConfigPatches` for the kubeadm v1beta4 config (where `extraArgs` is a name/value list) to expose the control-plane metrics?
- How does the Operator handle the `system:monitoring`-style auth for the scheduler and controller manager? (Expect: bearer token from Prometheus's own ServiceAccount plus TLS `insecureSkipVerify` in kind.)
