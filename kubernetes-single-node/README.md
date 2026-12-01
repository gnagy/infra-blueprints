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

### 6. Optional: no sync writes on the system disk

etcd calls `fsync` after every write, and almost all of its writes on an idle cluster are lease renewals: each
controller with leader election rewrites its lease every 2-5 s to show it is still alive. On ZFS each `fsync` is a
commit to the intent log in the main pool, so a small write reaches the SSD twice: once in the log and once in
place. Over the life of the test cluster's system disk, the intent log took 0.95 bytes for every byte of data.

None of this needs to survive a crash. After a restart every controller has a new identity and takes its lease again;
the old lease only makes it wait one lease duration. On ZFS the whole system disk can skip syncs.

The way that stays set is a storage of its own, whose dataset has `sync=disabled`. Every zvol created on it, moved
to it or recreated there inherits the property, and the VM config shows where the disk lives. Once per Proxmox node
(the storage definition is cluster-wide, the dataset is per node):

```shell
zfs create -o sync=disabled rpool/data-nosync
pvesm add zfspool local-zfs-nosync --pool rpool/data-nosync --content images --sparse 1
```

Then move the system disk there, with the VM running (about 20 s for a 32 GB disk holding 7 GB):

```shell
qm disk move 120 scsi0 local-zfs-nosync --delete 1
```

For a one-off, the property can also be set on the existing zvol, again with the VM running. It is lost whenever the
disk is recreated or moved, and `zfs inherit sync $DS` undoes it:

```shell
DS=$(pvesm path $(qm config 120 | sed -n 's/^scsi0: \([^,]*\).*/\1/p') | sed 's|^/dev/zvol/||')
zfs set sync=disabled $DS && zfs get sync $DS
```

Measured on the test cluster, idle, 5 minutes each way:

|                                             | `sync=standard` | `sync=disabled` |
|---------------------------------------------|-----------------|-----------------|
| Guest flush, mean                           | 1.09 ms         | 0.13 ms         |
| etcd update as the API server sees it, mean | 5.75 ms         | 2.86 ms         |
| Intent-log writes for this disk             | about 90 KB/s   | none            |
| Intent-log commits on the host              | 71/s            | 60/s            |
| CPU, wake-ups in the guest                  | unchanged       | unchanged       |

**What it costs.** A crash of the VM or of Talos loses nothing: the data is already in the host's memory. A crash or
power loss of the host loses the last 5 seconds or so of writes to this disk, and ZFS commits in all-or-nothing
groups, so the disk comes back as it was at an earlier moment, not torn. etcd and XFS recover from that as from a
power cut. What can go wrong is outside the disk: something the cluster did in those seconds and then forgot, such as
a CSI volume created and not recorded, which leaves an orphan to delete.

**Why only the system disk.** It holds etcd, container images, logs, `emptyDir` volumes and the machine config, all
either rebuilt or cheap to lose. Data that must survive lives elsewhere and keeps `sync=standard`: the local-path
data disk (`scsi1`) and Proxmox CSI volumes. Keep it that way: a `hostPath` volume into `/var` puts its data on the
relaxed disk.

**Not `cache=unsafe`.** Proxmox's disk cache mode `unsafe` also drops the guest's flushes, but through the host's page
cache, which writes back in any order. After a host crash the disk can hold a later write without an earlier one,
which can corrupt etcd or XFS. The ZFS property keeps the order.

**Not for etcd with members on several hosts.** There a member that loses writes it confirmed breaks the agreement
between members. A separate log device with power-loss protection is the way to make syncs cheap in that case.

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
- **`sync=disabled` set on a single zvol does not last.** Recreating the disk, moving it to another storage, cloning
  the VM or migrating it to another node makes a new zvol, which takes its setting from the dataset it lands in.
  Hence the separate storage: a disk on `local-zfs-nosync` keeps the property, and one moved off it loses it.

## References

- [topf](https://github.com/postfinance/topf)
- [Talos upgrades](https://docs.siderolabs.com/talos/latest/configure-your-talos-cluster/lifecycle-management/upgrading-talos)
- [Upgrading Kubernetes on Talos](https://docs.siderolabs.com/kubernetes-guides/advanced-guides/upgrading-kubernetes)
