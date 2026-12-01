# observability-main

Hands-on practice repo for the [Kubernetes Monitoring and Observability Learning Plan](https://github.com/robjcook/sync/blob/main/kubernetes-observability-learning-plan.md): seven phases of instrumenting, alerting on, and debugging a small platform, `obslab`, running on a local [kind](https://kind.sigs.k8s.io/) cluster.

## Progress

| Phase | Topic | Status |
| --- | --- | --- |
| 1 | Where Kubernetes metrics come from | Done, see [NOTES.md](NOTES.md) |
| 2 | Prometheus on Kubernetes with the Operator | |
| 3 | PromQL and the Kubernetes metrics that matter | |
| 4 | Alerting, SLOs, and runbooks | |
| 5 | Grafana dashboards as code | |
| 6 | Logs and traces: Alloy, Loki, OpenTelemetry, Tempo | |
| 7 | Scale, reliability, and operations | |

## Quick start

Requires Docker (Docker Desktop with at least 6 CPUs and 8 GB is enough through Phase 5; Phase 6 wants 12 GB), plus `brew install kind kubectl helm jq yq k9s`.

```bash
make up        # kind cluster "obslab" (1 control plane, 2 workers), podinfo, metrics-server
make top       # kubectl top nodes / pods
make capture   # re-sample raw /metrics from every source into raw/
make down      # delete the cluster
```

## Docs

- [How Pods run inside kind nodes](docs/how-kind-runs-pods.md): the node-as-container layers, Pod sandboxes and `pause`, kindnet routing, cgroups, and where kind differs from a real cluster, all shown with output from this cluster.

## Versions

| Component | Version |
| --- | --- |
| Kubernetes (kind node image) | v1.37.0 |
| kind | v0.33.0 |
| podinfo chart / app | 6.17.0 |
| metrics-server chart / app | 3.14.0 / v0.9.0 |
| kube-state-metrics chart / app (capture only) | 9.1.0 / v2.20.0 |
| prometheus-node-exporter chart / app (capture only) | 6.0.0 / v1.13.1 |

## Layout

```
kind/cluster.yaml          cluster definition
scripts/up.sh              recreate cluster + Phase 1 workloads from nothing (pinned chart versions)
scripts/capture-raw.sh     sample every metrics source into raw/
scripts/down.sh            delete the cluster
manifests/                 metrics-reader ServiceAccount bound to the built-in system:monitoring role
raw/                       captured exposition-format samples, one file per source, plus SERIES-COUNTS.md
NOTES.md                   phase write-ups
docs/                      explainers
Makefile                   wrappers
```
