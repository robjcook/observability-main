.PHONY: up down capture top status

up:        ## create the kind cluster and install Phase 1 workloads (idempotent)
	./scripts/up.sh

down:      ## delete the cluster
	./scripts/down.sh

capture:   ## re-capture raw /metrics samples from every source into raw/
	./scripts/capture-raw.sh

top:       ## latest-value CPU/memory from metrics-server
	kubectl top nodes && kubectl top pods -A --sort-by=memory

status:
	kubectl get nodes && kubectl -n obslab get pods -o wide
