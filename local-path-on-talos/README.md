# local-path on Talos

| Kind          | Building block                                                                                                                                   |
|---------------|--------------------------------------------------------------------------------------------------------------------------------------------------|
| Builds on     | Talos VMs with a data disk ([talos-vm-on-proxmox](../talos-vm-on-proxmox/README.md))                                                             |
| Verified with | Talos 1.14.7, Kubernetes 1.37, local-path-provisioner 0.0.37, November 2026                                                                      |
| Used by       | [kubernetes-single-node](../kubernetes-single-node/README.md), [kubernetes-hosted-control-planes](../kubernetes-hosted-control-planes/README.md) |

Node-local volumes: a folder per PersistentVolume on the node's own data disk. Fast and simple, and bound to that
node. Use it for data that is replicated by the application itself (etcd, databases with replicas) or tied to a
single-node cluster anyway. For volumes that follow a pod between nodes, see
[proxmox-csi-on-talos](../proxmox-csi-on-talos/README.md).

## Machine config

[`patches/local-path-volume.yaml`](patches/local-path-volume.yaml) makes the data disk a Talos **user volume** at
`/var/mnt/local-path-provisioner`. It must be a disk of its own:

- Talos grows `EPHEMERAL` (`/var`) over the whole system disk at first boot, so there is no room left to carve a
  volume from it afterwards.
- A plain folder under `/var/mnt` does not work either: the kubelet sees `/var/mnt` read-only except where a user
  volume is mounted. Provisioning fails with `mkdir /var/mnt/local-path-provisioner/: read-only file system`.

Check it after applying: `talosctl get volumestatus u-local-path-provisioner` should say `ready`. The disk can be
added to a running VM and the patch applied without a reboot.

## Install

```shell
kubectl apply -k .
```

[`kustomization.yaml`](kustomization.yaml) takes upstream's manifest, points it at the user volume, lets its
helper pod run (Talos's default Pod Security refuses host paths) and adds a second class,
[`local-retain`](storageclass-retain.yaml), next to upstream's `local-path`:

| Class          | On PVC delete  | Folder                    | For                                |
|----------------|----------------|---------------------------|------------------------------------|
| `local-path`   | folder deleted | generated name            | throwaway data, replicated data    |
| `local-retain` | folder kept    | `<namespace>/<pvc-name>/` | data to find again after a rebuild |

With `local-retain` and a data disk kept across a VM rebuild, a PVC with the same namespace and name in the new
cluster lands in the same folder, with its data.

## Pitfalls

- **Volumes are bound to their node.** A pod using one only runs there, and a job that mounts several volumes in
  one pod only works when they are all on the same node. On a multi-node cluster, run one pod per volume.
- **Neither class sets a default.** Name the class in every PVC, or mark one default with the annotation
  `storageclass.kubernetes.io/is-default-class: "true"`.

## References

- [local-path-provisioner](https://github.com/rancher/local-path-provisioner)
- [Talos user volumes](https://docs.siderolabs.com/talos/latest/configure-your-talos-cluster/storage-and-disk-management/disk-management/user)
