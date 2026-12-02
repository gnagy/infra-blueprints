# Proxmox CSI on Talos

| Kind          | Building block                                                                                                                                   |
|---------------|--------------------------------------------------------------------------------------------------------------------------------------------------|
| Builds on     | Talos VMs on Proxmox with ZFS storage ([talos-vm-on-proxmox](../talos-vm-on-proxmox/README.md))                                                  |
| Verified with | Proxmox VE 9.3, Talos 1.14.7, Kubernetes 1.37, chart 0.5.16 (plugin 0.22.1), November 2026                                                       |
| Used by       | [kubernetes-single-node](../kubernetes-single-node/README.md), [kubernetes-hosted-control-planes](../kubernetes-hosted-control-planes/README.md) |

Each PersistentVolume becomes a Proxmox disk (a zvol), hot-plugged into the VM where its pod runs and moved to
another VM when the pod moves. Volumes outlive pods, nodes and whole clusters when wanted. The plugin is
[sergelogvinov/proxmox-csi-plugin](https://github.com/sergelogvinov/proxmox-csi-plugin).

## How it is scoped

The plugin talks to the Proxmox API with a token. Per cluster:

- **A pool** `k8s-<cluster>` holding the cluster's VMs and the storage.
- **A user** `kubernetes-csi-<cluster>@pve` with a **privilege-separated token**, both given the role `CSI`
  (`VM.Audit VM.Config.Disk Datastore.Allocate Datastore.AllocateSpace Datastore.Audit`) on that pool only. A
  privilege-separated token gets the intersection of its own and its user's rights, so both need the ACL.
- **Its own `controllerVmID`**: an unused VM ID that owns detached volumes and names new ones
  (`vm-<controllerVmID>-pvc-<uuid>`). One per cluster, so their volumes can be told apart.

The plugin does not check who owns a volume. The pool ACL is the boundary between clusters, and it stops at the
storage: any cluster's token can reach any volume on that storage.

## Install

1. **Topology labels** on every node, [`patches/topology.yaml`](patches/topology.yaml): `region` names the
   Proxmox cluster, `zone` the Proxmox node. The plugin places volumes by them and finds the VM by its name; no
   Proxmox cloud controller is needed.

2. **Proxmox side and config Secret**, [`setup-proxmox.sh`](setup-proxmox.sh): role, pool, user, token, ACLs,
   and the Secret `csi-proxmox/proxmox-csi-config` written from the token without printing it. Run it again to
   replace the token.

   ```shell
   CLUSTER=k1 VMIDS="120" CONTROLLER_VMID=9120 ./setup-proxmox.sh
   ```

3. **The plugin**, [`values.yaml`](values.yaml):

   ```shell
   helm upgrade --install proxmox-csi oci://ghcr.io/sergelogvinov/charts/proxmox-csi-plugin --version 0.5.16 -n csi-proxmox -f values.yaml
   ```

Two storage classes:

| Class     | On PVC delete | For                                                              |
|-----------|---------------|------------------------------------------------------------------|
| `scratch` | zvol deleted  | caches, rebuildable data                                         |
| `keep`    | zvol kept     | data that outlives the app or the cluster; a new PV can adopt it |

A kept zvol is adopted by a PV with `volumeHandle: <region>/<zone>/<storage>/<zvol name>` and the claim bound to
it, which is how a rebuilt cluster gets its data back.

## Behaviour

- **A volume follows its pod:** with a pod moved to another VM, the volume detached and attached again with its
  data in about **24 s** (one Proxmox host, xfs, two workers).
- **Destroying a VM leaves CSI volumes alone:** `qm destroy --purge` frees only disks named after that VM.

## Pitfalls

- **The config key is `controllerVmID`.** The plugin's docs have spelled it `controllerVMID`, which is silently
  ignored, leaving the default 9999 for every cluster.
- **A ZFS snapshot of the VM blocks deleting a volume later:** a VM snapshot covers hot-plugged CSI disks too. Delete
  VM snapshots once an upgrade is known good.
- **The namespace needs privileged Pod Security**; the node plugin mounts host paths. The script labels it.
- **The sidecars never release their leases.** A restarted controller pod waits out the old leases (15 s by
  default) before attaching or creating volumes. With one replica, leader election can go:
  [kubernetes-single-node-tuning](../kubernetes-single-node-tuning/README.md).
- **Kept volumes accumulate.** Nothing deletes a `keep` zvol whose PV is gone; list them by the
  `vm-<controllerVmID>-pvc-` prefix and delete deliberately.

## References

- [Proxmox CSI plugin](https://github.com/sergelogvinov/proxmox-csi-plugin)
- [Proxmox user management](https://pve.proxmox.com/wiki/User_Management)
