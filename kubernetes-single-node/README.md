# Kubernetes on one Talos VM

| Kind          | Setup                                                                                                                                                                                                                                                                             |
|---------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Builds on     | [talos-vm-on-proxmox](../talos-vm-on-proxmox/README.md), [cilium-on-talos](../cilium-on-talos/README.md), [local-path-on-talos](../local-path-on-talos/README.md), [proxmox-csi-on-talos](../proxmox-csi-on-talos/README.md), [lan-load-balancer](../lan-load-balancer/README.md) |
| Verified with | Proxmox VE 9.3, Talos 1.14.5 to 1.14.7, Kubernetes 1.37.0 to 1.37.2, topf 0.6.2, November 2026                                                                                                                                                                                    |

A complete Kubernetes cluster in one VM: the node is control plane and worker. It is the cheapest cluster to run
and to reason about, and every upgrade or reboot of the node takes the whole cluster down for a few minutes.

## When to use it

- **Yes:** test and lab clusters, a cluster per experiment, workloads that can be down for 2-3 minutes during
  maintenance, or several small clusters where per-cluster overhead matters.
- **No:** something every other service depends on (DNS, the reverse proxy, sign-in). Each Talos upgrade, Kubernetes
  upgrade or node reboot is an outage; see "Upgrades" for the numbers. For those, see
  [kubernetes-hosted-control-planes](../kubernetes-hosted-control-planes/README.md).

## What it looks like

```mermaid
flowchart LR
  clients["Clients on the LAN"]
  proxy["Reverse proxy<br/>TLS, routes by name"]
  subgraph vm["VM 120: k1"]
    direction TB
    gw["Cilium Gateway<br/>Envoy on the node's :80"]
    l2["Cilium L2 announcements<br/>pool .136-.139"]
    talos["Talos on 192.168.1.120<br/>control plane + worker<br/>etcd, KubePrism, Cilium CNI"]
    lp["local-path"]
    csi["Proxmox CSI"]
  end
  data[("Data disk 20 GB<br/>WWN-selected")]
  pve[("Proxmox storage<br/>CSI volumes")]
  clients -->|HTTPS| proxy -->|"HTTP :80"| gw
  clients -->|"other protocols"| l2
  lp --> data
  csi -->|"hot-plugged disks"| pve
```

HTTP reaches apps through a reverse proxy outside the cluster that forwards to the node's port 80, where Cilium's
Gateway routes by hostname. Other protocols get a LoadBalancer address from the cluster's block of four.

## Build

### 1. The VM

Follow [talos-vm-on-proxmox](../talos-vm-on-proxmox/README.md) for the image, then:

```shell
VMID=120 NAME=k1 IMAGE=local:import/talos-1.14.7-<id8>-nocloud-amd64.qcow2 CORES=4 MEMORY=8192 DISK=32 DATA_DISK=20 POOL=k8s-k1 ./create-vm.sh
```

`POOL` puts it where the CSI token will reach (step 5). Create the pool first (`pveum pool add k8s-k1`) or let the
CSI script create it and add the VM afterwards.

### 2. Machine config

This blueprint uses [topf](https://github.com/postfinance/topf), which renders Talos machine configs from a node
list and folders of patches and applies them. Copy `topf/` and fill in the schematic ID in [`topf.yaml`](topf/topf.yaml), then copy the
building blocks' patches into `topf/all/`:

| Patch                                        | From                                                                                                                                                                            |
|----------------------------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `01-hostname.yaml.tpl` (here already)        | [talos-vm-on-proxmox](../talos-vm-on-proxmox/README.md)                                                                                                                         |
| `02-resolver.yaml`                           | [talos-vm-on-proxmox](../talos-vm-on-proxmox/patches/resolver.yaml)                                                                                                             |
| `03-topology.yaml`                           | [proxmox-csi-on-talos](../proxmox-csi-on-talos/patches/topology.yaml)                                                                                                           |
| `10-cni-none.yaml`, `11-kube-proxy-off.yaml` | [cilium-on-talos](../cilium-on-talos/README.md): [`no-cni.yaml`](../cilium-on-talos/patches/no-cni.yaml), [`no-kube-proxy.yaml`](../cilium-on-talos/patches/no-kube-proxy.yaml) |
| `20-local-path-volume.yaml`                  | [local-path-on-talos](../local-path-on-talos/patches/local-path-volume.yaml)                                                                                                    |

[`topf/control-plane/01-single-node.yaml`](topf/control-plane/01-single-node.yaml) is this setup's own: it lets
workloads run on the control plane and removes the label that would keep LoadBalancer announcers off the node.

```shell
cd topf && topf secrets
```

```shell
topf render && talosctl validate --config output/k1.yaml --mode metal
```

```shell
topf apply --auto-bootstrap
```

```shell
topf talosconfig > talosconfig && topf kubeconfig > kubeconfig && chmod 600 talosconfig kubeconfig secrets.yaml
```

`secrets.yaml` holds the cluster's CA keys: back it up somewhere safe and keep it out of version control
([`topf/.gitignore`](topf/.gitignore)). The kubeconfig topf writes is valid for 12 hours; run the command again for
a new one. Without a terminal, topf declines its own prompts: pass `--confirm=false` from scripts.

Without topf, the same is `talosctl gen secrets`, then `talosctl gen config k1 https://192.168.1.120:6443 --with-secrets secrets.yaml --config-patch @<patch>` for each patch, `talosctl apply-config --insecure` and
`talosctl bootstrap`.

The node turns `NotReady`, waiting for a CNI.

### 3. Cilium

Install as in [cilium-on-talos](../cilium-on-talos/README.md) with `operator.replicas: 1`, the Gateway API option and the L2
option from [lan-load-balancer](../lan-load-balancer/README.md) (Cilium's announcer suits a single node: its API is up
whenever the node is):

```shell
helm upgrade --install cilium cilium/cilium --version 1.20.5 -n kube-system -f values.yaml -f values-gateway.yaml -f values-l2.yaml --wait
```

Then the pool ([`lan-load-balancer/cilium/lb-pool.yaml`](../lan-load-balancer/cilium/lb-pool.yaml)) and the Gateway,
[`gateway.yaml`](gateway.yaml).

### 4. local-path

`kubectl apply -k` the folder of [local-path-on-talos](../local-path-on-talos/README.md).

### 5. Proxmox CSI

As in [proxmox-csi-on-talos](../proxmox-csi-on-talos/README.md), with `CLUSTER=k1 VMIDS=120 CONTROLLER_VMID=9120`.

### 6. Optional: tuning

[kubernetes-single-node-tuning](../kubernetes-single-node-tuning/README.md) makes the idle cluster quieter and its
restarts quicker: no leader election where one node makes it pointless, longer leases elsewhere, a smaller audit
log and a system disk without sync writes. Two of its settings are only safe while the cluster has one node.

### 7. Optional: signing in with OIDC

[kubernetes-oidc-on-talos](../kubernetes-oidc-on-talos/README.md) lets people sign in with the lab's identity
provider and gives them rights by group, so the admin kubeconfig from step 2 is left for break-glass.

## Upgrades

Talos and Kubernetes are upgraded separately. Before a Talos upgrade, take an etcd snapshot
(`talosctl -n 192.168.1.120 -e 192.168.1.120 etcd snapshot k1-etcd.db`, which holds every Secret: keep it private)
and a VM snapshot; delete the VM snapshot once the upgrade is good (see the CSI pitfall about snapshots).

**Talos:** set `talosVersion` in `topf.yaml`, then:

```shell
topf upgrade --drain=false
```

`--drain=false`, since one node has nowhere to drain to. Afterwards `topf apply --dry-run` shows the stored machine
config still naming the old installer image; `topf apply --mode no-reboot` fixes it.

**Kubernetes:** no reboot.

```shell
talosctl -n 192.168.1.120 -e 192.168.1.120 upgrade-k8s --to <version>
```

Then set `kubernetesVersion` in `topf.yaml`; `topf apply --dry-run` should report no changes.

Measured (Talos 1.14.5 to 1.14.7, Kubernetes 1.37.0 to 1.37.2):

|                                                             | Talos           | Kubernetes |
|-------------------------------------------------------------|-----------------|------------|
| Whole command                                               | 3 min 48 s      | 2 min 40 s |
| Installer download, workloads still up                      | 1 min 44 s      | -          |
| Kubernetes API down                                         | 70 s            | 42 s       |
| An app with a CSI volume, reached through the reverse proxy | down 2 min 26 s | not down   |

Of the app's outage, about 30 s is every pod waiting for Cilium's Envoy after the reboot (cilium-on-talos, "After a
reboot"), and some is the CSI volume being attached again. Old pods stay listed as `Completed` after the reboot:
`kubectl delete pod -A --field-selector=status.phase==Succeeded`.

## Rebuilding without losing data

- **local-path data** lives on the data disk. Before destroying the VM, detach it and rename its zvol
  (`zfs rename <pool>/vm-120-disk-2 <pool>/k1-data`); before the new VM's first boot, rename it back and attach it.
  Talos mounts it again by its label, and `local-retain` volumes find their folders by namespace and name.
- **Proxmox CSI `keep` volumes** survive the VM. Adopt them in the new cluster by `volumeHandle`.
- **`qm destroy <vmid> --purge`** also removes the VM from its pool.

## Pitfalls

- **The VM accepts any machine config while in maintenance mode**: apply yours as soon as it is up.
- **An image cache** (Talos can bake the platform's images into its boot image) saves the platform's image pulls
  when a cluster is created, about 0.8 GB here. It does not shorten an upgrade's outage: the images are already on
  the node, and the outage is the reboot and the waits after it. Worth it only for clusters created often.
- **Exactly one etcd member:** losing the system disk loses the cluster's state. Keep etcd snapshots off the VM.
- **A rolling update needs room for a second pod.** An app that requests a large share of the node's CPU, for
  example 2 CPUs Guaranteed on 4 vCPUs, never finishes a rolling update: the surge pod stays Pending while the old
  one keeps serving, so nothing breaks but every release hangs. Request little CPU (what it uses idle, say 250m),
  set no CPU limit, and keep the memory request equal to its limit; or use `maxSurge: 0` and accept the gap.
  Seen with a JVM app that used 2.3 CPUs while starting.
- **topf declines its own confirmations without a terminal.** From a script or an agent, `topf secrets` and
  `topf apply` do nothing unless given `--confirm=false`.

## References

- [topf](https://github.com/postfinance/topf)
- [Talos upgrades](https://docs.siderolabs.com/talos/latest/configure-your-talos-cluster/lifecycle-management/upgrading-talos)
- [Upgrading Kubernetes on Talos](https://docs.siderolabs.com/kubernetes-guides/advanced-guides/upgrading-kubernetes)
