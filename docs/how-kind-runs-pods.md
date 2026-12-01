# How Pods Run Inside kind Nodes

A walkthrough of what actually happens when a Pod runs on a [kind](https://kind.sigs.k8s.io/) cluster, written for a DevOps engineer who already knows containers and basic Kubernetes. Every example comes from the `obslab` cluster in this repo (kind v0.33.0, Kubernetes v1.37.0, Docker Desktop on Apple Silicon), captured from `obslab-worker2` on 2026-12-01. PIDs, IDs, and veth names will differ on your machine. The structure won't.

**Short version:** a kind "node" is a privileged Docker container that boots like a small Linux machine, running systemd, containerd, and the kubelet the same way a real node does. Your Pods are containers started by that inner containerd. So they're containers nested inside a container, which in practice just means more Linux processes on the same kernel, wrapped in more namespaces and cgroups.

---

## The layers

```
macOS
└─ Docker Desktop's Linux VM (linuxkit kernel): the ONLY kernel in this whole picture
   └─ docker container "obslab-worker2"  (image kindest/node:v1.37.0, --privileged, IP 172.19.0.3)
      ├─ PID 1   systemd               ← boots like a VM, not like a normal one-process container
      ├─ PID 129 containerd            ← its OWN container runtime, separate from Docker's
      ├─ PID 234 kubelet               ← registers with the API server on the control-plane container
      └─ containerd-shim-runc-v2 (one per Pod)
         ├─ /pause                     ← holds the Pod's namespaces open
         └─ ./podinfo --port=9898 …    ← the app
```

Docker isn't involved inside the node at all. The kubelet talks [CRI](https://kubernetes.io/docs/concepts/architecture/cri/) to the node's own containerd, which runs Pods through `runc`, exactly as it would on an EKS or kubeadm node. Docker's only job is running the node containers themselves:

```
$ docker ps --format '{{.Names}}\t{{.Image}}' | grep obslab
obslab-worker2        kindest/node:v1.37.0
obslab-worker         kindest/node:v1.37.0
obslab-control-plane  kindest/node:v1.37.0
```

Inside a node, the process tree shows the whole stack:

```
$ docker exec obslab-worker2 ps -eo pid,ppid,comm --sort=pid
    PID    PPID COMMAND
      1       0 systemd
    129       1 containerd
    234       1 kubelet
    700       1 containerd-shim
    718       1 containerd-shim
    756     700 pause
    759     718 pause
    827     718 podinfo
    867     700 podinfo
```

Each `podinfo` process has a `pause` sibling under the same shim. That pairing is one Pod.

---

## What happens when a Pod starts

### 1. Scheduling

The scheduler (a static Pod inside `obslab-control-plane`) assigns the Pod to `obslab-worker2`. The kubelet on that node watches the API server, sees the assignment, and asks containerd over CRI to create a **Pod sandbox**.

### 2. The sandbox and the pause container

containerd starts a `containerd-shim-runc-v2` process (PIDs 700 and 718 above), which starts the [`pause`](https://github.com/kubernetes/kubernetes/tree/master/build/pause) container. `pause` does nothing except exist. It owns the Pod's network namespace (and in some setups its IPC namespace), so the Pod's IP survives the app container crashing and restarting. Every container in the Pod joins the namespaces `pause` holds.

```
$ docker exec obslab-worker2 crictl pods
POD ID         STATE   NAME                      NAMESPACE
977b2eec4d395  Ready   podinfo-c6497595d-55vt7   obslab
120ddb1c33301  Ready   podinfo-c6497595d-2bk99   obslab
0dea59075d5ec  Ready   kindnet-p5c5x             kube-system
626e59101fde1  Ready   kube-proxy-8hjvk          kube-system
```

### 3. Pod networking (CNI)

The kubelet calls the [CNI](https://www.cni.dev/) plugin, which in kind is **kindnet**. It creates a veth pair, moves one end into the Pod's network namespace, assigns an IP from this node's Pod range (`10.244.2.0/24`), and adds a host route for it:

```
$ docker exec obslab-worker2 ip route
default via 172.19.0.1 dev eth0
10.244.0.0/24 via 172.19.0.2 dev eth0          ← Pods on obslab-control-plane
10.244.1.0/24 via 172.19.0.4 dev eth0          ← Pods on obslab-worker
10.244.2.2 dev veth9167c3de scope host         ← podinfo-…-2bk99
10.244.2.3 dev veth34b359d3 scope host         ← podinfo-…-55vt7
172.19.0.0/16 dev eth0 proto kernel scope link src 172.19.0.3
```

The isolation is easy to confirm. The podinfo process and the node's PID 1 are in different network namespaces:

```
$ docker exec obslab-worker2 sh -c 'readlink /proc/<podinfo-pid>/ns/net /proc/1/ns/net'
net:[4026533557]    ← the Pod's namespace (owned by pause)
net:[4026532569]    ← the node container's namespace
```

### 4. The app container

containerd unpacks `ghcr.io/stefanprodan/podinfo:6.17.0` from **its own image store** inside the node and starts the process (PIDs 827 and 867) as a child of the same shim, joined to the `pause` container's namespaces.

```
$ docker exec obslab-worker2 crictl ps
CONTAINER      IMAGE          STATE    NAME         POD ID
92dfd23257f2b  f86f68d24ba57  Running  podinfo      120ddb1c33301
9d1efde8f1366  f86f68d24ba57  Running  podinfo      977b2eec4d395
9299a42f62dcd  550b682d81d41  Running  kube-proxy   626e59101fde1
29707f02bb702  8e13ccc0aaa68  Running  kindnet-cni  0dea59075d5ec
```

### 5. Resource accounting (cgroups)

The kubelet places each container in a cgroup whose path encodes the Pod's [QoS class](https://kubernetes.io/docs/concepts/workloads/pods/pod-qos/):

```
$ docker exec obslab-worker2 cat /proc/<podinfo-pid>/cgroup
0::/kubelet.slice/kubelet-kubepods.slice/kubelet-kubepods-burstable.slice/
   kubelet-kubepods-burstable-pod0c83d98c_9574_4205_84ed_fc9e74345c7f.slice/
   cri-containerd-9d1efde8f1366556e765c852ea1352068d204ff24f0e71617bb74acb073ef32d.scope
```

That hierarchy (all Pods → QoS class → Pod → container) is exactly what cAdvisor reports. It's why cAdvisor emits Pod-level, QoS-level, and node-level series with `container=""` alongside the real per-container series, and why Prometheus queries filter on `container!=""` to avoid double counting. See Phase 1, finding 3, in [NOTES.md](../NOTES.md).

---

## How Pods on different nodes reach each other

All node containers sit on a Docker bridge network named `kind` (`172.19.0.0/16` here). Each node owns a `/24` of Pod IPs, and kindnet installs plain routes to the other nodes' ranges via their node IPs (the `10.244.0.0/24 via 172.19.0.2` lines above).

There's no overlay and no VXLAN, just L3 routing over the Docker bridge. A packet from a Pod on `obslab-worker2` to a Pod on `obslab-worker` goes:

```
Pod netns ─veth─► worker2 node netns ─route 10.244.1.0/24 via 172.19.0.4─► Docker bridge "kind"
          ─► worker node netns ─veth─► destination Pod netns
```

[Services](https://kubernetes.io/docs/concepts/services-networking/service/) add one more step. kube-proxy runs as a Pod on every node and writes iptables/nftables rules inside each node container that rewrite a Service's ClusterIP to one of its Pod IPs.

---

## Why the node container must be privileged

```
$ docker inspect obslab-worker2 --format '{{.HostConfig.Privileged}}'
true
```

Privileged mode lets the node container:

- create namespaces and cgroups for the nested Pod containers
- write netfilter (iptables/nftables) rules for kube-proxy and CNI
- mount filesystems for volumes
- load kernel modules (`/lib/modules` is mounted in from the VM)

`/var` is a Docker volume, so containerd's image store and container layers live outside the node container's writable layer and survive a `docker restart`.

---

## Where kind differs from a real cluster

| Difference | Consequence |
| --- | --- |
| **One kernel, one machine.** Every node shares the Docker VM's kernel, CPU, and RAM | Node-level metrics describe the laptop, not a node. node-exporter reports the same `node_memory_MemTotal_bytes` (the whole VM, about 8.3 GB here) on every node. A noisy Pod on one "node" slows the others |
| **Two image stores.** Docker Desktop has one; each node's containerd has its own | An image you `docker build` locally isn't visible to the cluster. Use `kind load docker-image myapp:dev --name obslab` or a local registry, otherwise you get `ImagePullBackOff` for an image `docker images` clearly shows |
| **Node failure is a container stop.** `docker stop obslab-worker` makes the node `NotReady` | A cheap way to practise node-down alerts and Pod eviction, but not a real hardware or kernel failure |
| **Control-plane components bind to 127.0.0.1** inside the control-plane container | Prometheus can't scrape the scheduler, controller manager, etcd, or kube-proxy without kubeadm config patches (Phase 2) |
| **Privileged nested containers** | Fine for a laptop lab. Not a security boundary, and not suitable for multi-tenant CI |
| **No cloud integrations.** `LoadBalancer` Services stay `Pending` and storage is `local-path` on the node | Use port-forwarding or [cloud-provider-kind](https://github.com/kubernetes-sigs/cloud-provider-kind) for LoadBalancers. Persistent data lives in the node container's `/var` volume |

---

## Explore it yourself

Open a shell on a node:

```bash
docker exec -it obslab-worker2 bash
```

Then, inside the node:

```bash
crictl pods                       # Pod sandboxes the kubelet asked for
crictl ps                         # running containers, with their Pod IDs
crictl images                     # the node's own image store (note: no images from your Mac's Docker)
crictl inspect <container-id> | jq '.info.pid'   # host PID of a container's main process
ps -ef --forest | less            # systemd → containerd → shims → pause + app
ip route                          # Pod routes and routes to other nodes' Pod CIDRs
ip -br link | grep veth           # one veth per Pod
systemctl status kubelet          # the kubelet is a systemd service here, like on a real node
journalctl -u kubelet -f          # kubelet logs: sandbox creation, probe failures, evictions
```

`crictl` is the same tool you'd use on a real EKS, GKE, or kubeadm node when `kubectl` isn't enough, so practising here carries straight over.

---

## Further reading

- [kind: Initial design](https://kind.sigs.k8s.io/docs/design/initial/) and [node image](https://kind.sigs.k8s.io/docs/design/node-image/): how and why kind nodes are built this way
- [kind: Loading an image into your cluster](https://kind.sigs.k8s.io/docs/user/quick-start/#loading-an-image-into-your-cluster) and [local registry](https://kind.sigs.k8s.io/docs/user/local-registry/)
- [Container Runtime Interface (CRI)](https://kubernetes.io/docs/concepts/architecture/cri/) and [crictl debugging guide](https://kubernetes.io/docs/tasks/debug/debug-cluster/crictl/)
- [Pod QoS classes](https://kubernetes.io/docs/concepts/workloads/pods/pod-qos/) and [Node resource managers / cgroup drivers](https://kubernetes.io/docs/concepts/architecture/cgroups/)
- [Cluster networking](https://kubernetes.io/docs/concepts/cluster-administration/networking/) and the [CNI specification](https://www.cni.dev/docs/spec/)
- Ian Lewis, [The Almighty Pause Container](https://www.ianlewis.org/en/almighty-pause-container): what `pause` does and why
