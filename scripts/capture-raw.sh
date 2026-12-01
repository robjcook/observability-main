#!/usr/bin/env bash
# Capture raw Prometheus exposition samples from every Phase 1 metrics source into raw/.
# kube-state-metrics and node-exporter are installed only for the capture and then removed,
# because Phase 2's kube-prometheus-stack brings its own copies (two node-exporters would
# fight over hostPort 9100).
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=raw
NODE=obslab-worker2          # the worker the podinfo Pods landed on
CP=obslab-control-plane
KSM_CHART_VERSION=9.1.0
NODE_EXPORTER_CHART_VERSION=6.0.0
mkdir -p "$OUT"

# sample <file> <regex>: keep HELP/TYPE lines and up to 3 samples per matching metric family
sample() {
  local file=$1 re=$2
  awk -v re="$re" '
    /^# (HELP|TYPE) / { name=$3; if (name ~ re) print; next }
    { split($0, a, /[{ ]/); n=a[1]; base=n; sub(/_(bucket|sum|count|total)$/, "", base)
      if ((n ~ re || base ~ re) && seen[n]++ < 3) print }' "$file"
}
stop() { kill "$1" 2>/dev/null; wait "$1" 2>/dev/null || true; }
count() { grep -vc '^#' "$1" || true; }

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
summary="$OUT/SERIES-COUNTS.md"
printf '# Series exposed per source\n\nCaptured %s against a fresh `obslab` cluster (Kubernetes %s).\n\n| Source | Endpoint | Series |\n| --- | --- | --- |\n' \
  "$(date -u +%Y-%m-%dT%H:%MZ)" "$(kubectl version -o json | jq -r .serverVersion.gitVersion)" > "$summary"
record() { printf '| %s | `%s` | %s |\n' "$1" "$2" "$(count "$3")" >> "$summary"; }

# 1. cAdvisor (inside the kubelet), via the API server's node proxy
kubectl get --raw "/api/v1/nodes/$NODE/proxy/metrics/cadvisor" > "$tmp/cadvisor"
sample "$tmp/cadvisor" '^container_(cpu_usage_seconds|memory_working_set_bytes|memory_usage_bytes|cpu_cfs_throttled_periods|network_receive_bytes)' > "$OUT/cadvisor.txt"
record "cAdvisor ($NODE)" "/api/v1/nodes/$NODE/proxy/metrics/cadvisor" "$tmp/cadvisor"

# 2. kubelet's own metrics, and the resource endpoint that metrics-server actually reads
kubectl get --raw "/api/v1/nodes/$NODE/proxy/metrics" > "$tmp/kubelet"
sample "$tmp/kubelet" '^kubelet_(running_pods|running_containers|pod_start_duration_seconds)$' > "$OUT/kubelet.txt"
record "kubelet ($NODE)" "/api/v1/nodes/$NODE/proxy/metrics" "$tmp/kubelet"
kubectl get --raw "/api/v1/nodes/$NODE/proxy/metrics/resource" > "$tmp/resource"
cp "$tmp/resource" "$OUT/kubelet-resource.txt"
record "kubelet resource ($NODE)" "/api/v1/nodes/$NODE/proxy/metrics/resource" "$tmp/resource"

# 3. API server
kubectl get --raw /metrics > "$tmp/apiserver"
sample "$tmp/apiserver" '^apiserver_(request_duration_seconds|request|current_inflight_requests)$' > "$OUT/apiserver.txt"
record "kube-apiserver" "/metrics" "$tmp/apiserver"

# 4. Other control-plane components. kubeadm binds them to 127.0.0.1, so we curl from inside
#    the control-plane node container with a token for the least-privilege metrics-reader SA.
kubectl apply -f manifests/metrics-reader.yaml >/dev/null
TOKEN=$(kubectl -n kube-system create token metrics-reader --duration=10m)
cpcurl() { docker exec "$CP" curl -sk -H "Authorization: Bearer $TOKEN" "$1"; }
cpcurl https://127.0.0.1:10259/metrics > "$tmp/scheduler"
sample "$tmp/scheduler" '^scheduler_(pending_pods|schedule_attempts|scheduling_attempt_duration_seconds)$' > "$OUT/kube-scheduler.txt"
record "kube-scheduler" "https://127.0.0.1:10259/metrics" "$tmp/scheduler"
cpcurl https://127.0.0.1:10257/metrics > "$tmp/kcm"
sample "$tmp/kcm" '^workqueue_(depth|adds)$' > "$OUT/kube-controller-manager.txt"
record "kube-controller-manager" "https://127.0.0.1:10257/metrics" "$tmp/kcm"
docker exec "$CP" curl -s http://127.0.0.1:2381/metrics > "$tmp/etcd"
sample "$tmp/etcd" '^etcd_(disk_wal_fsync_duration_seconds|disk_backend_commit_duration_seconds|server_has_leader|server_leader_changes_seen)$' > "$OUT/etcd.txt"
record "etcd" "http://127.0.0.1:2381/metrics" "$tmp/etcd"
docker exec "$CP" curl -s http://127.0.0.1:10249/metrics > "$tmp/kube-proxy"
sample "$tmp/kube-proxy" '^kubeproxy_sync_proxy_rules_duration_seconds$' > "$OUT/kube-proxy.txt"
record "kube-proxy ($CP)" "http://127.0.0.1:10249/metrics" "$tmp/kube-proxy"

# 5. CoreDNS (listens on all interfaces on :9153)
COREDNS_IP=$(kubectl -n kube-system get pod -l k8s-app=kube-dns -o jsonpath='{.items[0].status.podIP}')
docker exec "$CP" curl -s "http://$COREDNS_IP:9153/metrics" > "$tmp/coredns"
sample "$tmp/coredns" '^coredns_(dns_requests|dns_responses|dns_request_duration_seconds)$' > "$OUT/coredns.txt"
record "CoreDNS" "http://<pod-ip>:9153/metrics" "$tmp/coredns"

# 6. The app: podinfo
# Port-forward to ONE Pod (both ports), make some traffic including errors, then read its metrics.
POD=$(kubectl -n obslab get pod -l app.kubernetes.io/name=podinfo -o name | head -1)
kubectl -n obslab port-forward "$POD" 19898:9898 19797:9797 >/dev/null 2>&1 & PF=$!
sleep 2
for p in / / / /healthz /status/500 /status/500 /status/404 /delay/1; do curl -s -o /dev/null "localhost:19898$p"; done
curl -s localhost:19797/metrics > "$tmp/podinfo"
stop $PF
sample "$tmp/podinfo" '^(http_request_duration_seconds|http_requests|process_resident_memory_bytes|go_goroutines)$' > "$OUT/podinfo.txt"
record "podinfo (one Pod)" ":9797/metrics" "$tmp/podinfo"

# 7. kube-state-metrics and node-exporter, installed just for this capture
helm upgrade --install ksm prometheus-community/kube-state-metrics --version "$KSM_CHART_VERSION" -n phase1-capture --create-namespace --wait >/dev/null
helm upgrade --install node-exporter prometheus-community/prometheus-node-exporter --version "$NODE_EXPORTER_CHART_VERSION" -n phase1-capture --wait >/dev/null
kubectl -n phase1-capture port-forward svc/ksm-kube-state-metrics 18080:8080 >/dev/null 2>&1 & PF=$!
sleep 2; curl -s localhost:18080/metrics > "$tmp/ksm"; stop $PF
sample "$tmp/ksm" '^kube_(deployment_spec_replicas|deployment_status_replicas_available|pod_status_phase|pod_container_status_restarts|pod_container_resource_requests|node_status_condition)' > "$OUT/kube-state-metrics.txt"
record "kube-state-metrics" "svc/ksm-kube-state-metrics:8080/metrics" "$tmp/ksm"
NE_POD=$(kubectl -n phase1-capture get pod -l app.kubernetes.io/name=prometheus-node-exporter --field-selector spec.nodeName=$NODE -o name)
kubectl -n phase1-capture port-forward "$NE_POD" 19100:9100 >/dev/null 2>&1 & PF=$!
sleep 2; curl -s localhost:19100/metrics > "$tmp/node"; stop $PF
sample "$tmp/node" '^node_(cpu_seconds|memory_MemAvailable_bytes|memory_MemTotal_bytes|filesystem_avail_bytes|load1)$' > "$OUT/node-exporter.txt"
record "node-exporter ($NODE)" ":9100/metrics" "$tmp/node"
helm -n phase1-capture uninstall ksm node-exporter >/dev/null
kubectl delete namespace phase1-capture --wait=false >/dev/null

echo "Wrote $(ls "$OUT" | wc -l | tr -d ' ') files to $OUT/"
cat "$summary"
