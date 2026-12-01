#!/usr/bin/env bash
# Recreate the obslab cluster and Phase 1 workloads from nothing. Safe to re-run.
set -euo pipefail
cd "$(dirname "$0")/.."

CLUSTER=obslab
PODINFO_CHART_VERSION=6.17.0
METRICS_SERVER_CHART_VERSION=3.14.0

if ! kind get clusters | grep -qx "$CLUSTER"; then
  kind create cluster --config kind/cluster.yaml
fi
kubectl config use-context "kind-$CLUSTER" >/dev/null

helm repo add podinfo https://stefanprodan.github.io/podinfo >/dev/null 2>&1 || true
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ >/dev/null 2>&1 || true
helm repo update podinfo metrics-server >/dev/null

# podinfo: the app we observe. Two replicas so per-Pod queries have something to compare.
helm upgrade --install podinfo podinfo/podinfo --version "$PODINFO_CHART_VERSION" \
  -n obslab --create-namespace --set replicaCount=2 --wait

# metrics-server: latest-value CPU/memory for `kubectl top` and the HPA.
# kind's kubelets use self-signed serving certs, hence --kubelet-insecure-tls (lab only).
helm upgrade --install metrics-server metrics-server/metrics-server \
  --version "$METRICS_SERVER_CHART_VERSION" -n kube-system \
  --set 'args={--kubelet-insecure-tls}' --wait

kubectl get nodes -o wide
kubectl -n obslab get pods -o wide
