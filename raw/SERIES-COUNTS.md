# Series exposed per source

Captured 2026-12-01T01:56Z against a fresh `obslab` cluster (Kubernetes v1.37.0).

| Source | Endpoint | Series |
| --- | --- | --- |
| cAdvisor (obslab-worker2) | `/api/v1/nodes/obslab-worker2/proxy/metrics/cadvisor` | 1710 |
| kubelet (obslab-worker2) | `/api/v1/nodes/obslab-worker2/proxy/metrics` | 1970 |
| kubelet resource (obslab-worker2) | `/api/v1/nodes/obslab-worker2/proxy/metrics/resource` | 44 |
| kube-apiserver | `/metrics` | 26665 |
| kube-scheduler | `https://127.0.0.1:10259/metrics` | 2706 |
| kube-controller-manager | `https://127.0.0.1:10257/metrics` | 3898 |
| etcd | `http://127.0.0.1:2381/metrics` | 1673 |
| kube-proxy (obslab-control-plane) | `http://127.0.0.1:10249/metrics` | 817 |
| CoreDNS | `http://<pod-ip>:9153/metrics` | 168 |
| podinfo (one Pod) | `:9797/metrics` | 135 |
| kube-state-metrics | `svc/ksm-kube-state-metrics:8080/metrics` | 1232 |
| node-exporter (obslab-worker2) | `:9100/metrics` | 1547 |
