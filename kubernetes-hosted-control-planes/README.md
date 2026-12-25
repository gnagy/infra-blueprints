# Kubernetes with hosted control planes

| Kind          | Setup                                                                                                                                                                                                                                                                             |
|---------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Builds on     | [talos-vm-on-proxmox](../talos-vm-on-proxmox/README.md), [cilium-on-talos](../cilium-on-talos/README.md), [local-path-on-talos](../local-path-on-talos/README.md), [proxmox-csi-on-talos](../proxmox-csi-on-talos/README.md), [lan-load-balancer](../lan-load-balancer/README.md) |
| Verified with | Proxmox VE 9.3, Talos 1.14.6 and 1.14.7, Kubernetes 1.37.1 to 1.37.3, Kamaji 26.11.5-edge, kamaji-etcd 0.18.1, talos-csr-signer (Cozystack v1.6.0 build), topf 0.6.2, November 2026                                                                                               |

Several Kubernetes clusters whose control planes run as pods on one small management cluster, while each cluster
(a *tenant*) has worker VMs of its own. The management cluster is three Talos VMs running
[Kamaji](https://kamaji.clastix.io); every tenant gets highly available API servers and its own etcd without three
control-plane VMs of its own. Its workers keep serving while its control plane is upgraded, moved, or gone for
minutes. It is the pattern [Cozystack](https://cozystack.io) uses for Talos tenants, built here from the parts.

## When to use it

- **Yes:** several clusters on one or a few Proxmox hosts, where at least one (DNS, the reverse proxy, sign-in)
  must keep serving through upgrades, and separate clusters per role are wanted (blast radius, separate upgrades).
  With three or more tenants it costs less memory than a 3-node cluster per role.
- **No:** a single cluster (a 3-node cluster is simpler), or clusters that can take a few minutes of downtime per
  upgrade ([kubernetes-single-node](../kubernetes-single-node/README.md) is simpler). And on one Proxmox host, nothing survives
  a reboot of the host itself.

## What it looks like

```mermaid
flowchart LR
  clients["Clients on the LAN"]
  subgraph t1["Tenant t1"]
    direction TB
    apps["Apps<br/>Traefik on .140 (MetalLB)"]
    workers["Talos workers, VMs 128 and 129<br/>kubelet via KubePrism<br/>Cilium, MetalLB, Proxmox CSI"]
  end
  subgraph mgmt["Management cluster mgmt"]
    direction TB
    subgraph ns["Namespace t1"]
      api["API server x2<br/>+ talos-csr-signer<br/>on .144 (Cilium L2)"]
      etcd[("etcd-t1 x3<br/>local-path")]
    end
    platform["VMs 132-134, API on VIP .135<br/>Talos control planes x3, etcd<br/>Cilium, Kamaji, cert-manager, local-path"]
  end
  clients -->|".140"| apps
  workers -->|":6443 Kubernetes API<br/>:50001 Talos certificates"| api
  api -.->|"Konnectivity:<br/>logs, exec"| workers
  api --> etcd
```

- **The tenant's API** is a LoadBalancer Service on the management cluster (`.144`), announced by its Cilium. Workers
  reach it through KubePrism; `kubectl logs` and `exec` reach the workers back through Konnectivity.
- **talos-csr-signer** runs beside each API server and answers on port 50001 of the same address: Talos workers ask
  their control plane to sign their Talos API certificate, which a non-Talos control plane cannot do without it.
- **Each tenant's etcd** is its own 3-member StatefulSet in its namespace, on local-path, one member per node.
- **Each tenant's LoadBalancer addresses** are announced by MetalLB in the tenant, not Cilium: Cilium's announcer
  gives addresses up when the tenant's API is away, MetalLB's does not ([lan-load-balancer](../lan-load-balancer/README.md)).

## Sizing

| Part                                                 | Each                                       | Measured                          |
|------------------------------------------------------|--------------------------------------------|-----------------------------------|
| Management node                                      | 2 cores, 4 GB, 20 GB disk + 5 GB data disk | about 1.3 GB used with one tenant |
| Kamaji, cert-manager, one tenant's API pods and etcd |                                            | about 1 GB in all                 |
| Tenant worker                                        | 2 cores, 3 GB, 16 GB disk                  | 0.6-0.9 GB used with a small app  |

A management cluster with three small tenants of two workers each comes to about 30 GB of VM memory.

## Addresses

| What                                              | Example                                                        |
|---------------------------------------------------|----------------------------------------------------------------|
| Management nodes                                  | `192.168.1.132`-`.134`                                         |
| Management API (Talos VIP)                        | `192.168.1.135`                                                |
| Tenant API addresses (management cluster's pool)  | `192.168.1.144`-`.147`                                         |
| Tenant workers                                    | `192.168.1.128`, `.129` for `t1`                               |
| Tenant LoadBalancer pool (in the tenant, MetalLB) | `192.168.1.140`-`.143` for `t1`                                |
| Tenant pod and service ranges                     | `10.245.0.0/16`, `10.97.0.0/16` for `t1`: distinct per cluster |

## Build the management cluster

Files in `management/`, starting with [`helmfile.yaml`](management/helmfile.yaml).

1. **VMs**, with [talos-vm-on-proxmox](../talos-vm-on-proxmox/README.md): three of them, each with a data disk for the
   tenants' etcds.

   ```shell
   for n in 1 2 3; do VMID=$((131+n)) NAME=mgmt-$n IMAGE=<image> CORES=2 MEMORY=4096 DISK=20 DATA_DISK=5 POOL=k8s-mgmt ./create-vm.sh; done
   ```

2. **Machine config** with topf ([kubernetes-single-node](../kubernetes-single-node/README.md) explains topf): copy
   `management/topf/` ([`topf.yaml`](management/topf/topf.yaml)), and into `all/` the resolver patch, Cilium's two patches and the
   local-path volume patch from the building blocks. [`control-plane/01-schedulable.yaml`](management/topf/control-plane/01-schedulable.yaml)
   makes the three nodes schedulable and adds the **Talos VIP** (`Layer2VIPConfig`) that is the cluster's endpoint.

   ```shell
   cd management/topf && topf secrets && topf apply --auto-bootstrap
   ```

   ```shell
   topf talosconfig > talosconfig && topf kubeconfig > kubeconfig && chmod 600 talosconfig kubeconfig secrets.yaml
   ```

   etcd had three members and the API answered on the VIP about 35 s after the apply.

3. **Platform**: [`management/helmfile.yaml`](management/helmfile.yaml) installs Cilium (with L2 announcements:
   the management cluster's own API stays up while one node is down, so Cilium's announcer suits here),
   cert-manager and Kamaji. Kamaji's chart is only published as `0.0.0+latest`, so pull it into `charts/` and keep
   that file; the image is pinned in [`kamaji-values.yaml`](management/kamaji-values.yaml), and the bundled shared
   etcd is off.

   ```shell
   helm pull clastix/kamaji --repo https://clastix.github.io/charts --version 0.0.0+latest -d charts
   ```

   ```shell
   KUBECONFIG=topf/kubeconfig helmfile sync && kubectl --kubeconfig topf/kubeconfig apply -f lb-pool.yaml
   ```

   Then local-path from [local-path-on-talos](../local-path-on-talos/README.md).

## Add a tenant

Copy `tenant/` per tenant, rename `t1` throughout `tenant.yaml`, and fill in
[`tenant.env`](tenant/tenant.env). Run the steps from that folder. The scripts read `tenant.env` and use the
management cluster's kubeconfig or the tenant's as each step needs.

1. **The workers' Talos secrets**, once: `talosctl gen secrets -o secrets.yaml` (mode 600). The workers' Talos CA
   lives in it; the signer needs it before the tenant starts.

2. **The signer's Secret** on the management cluster: [`./talos-ca-secret.sh`](tenant/talos-ca-secret.sh) (needs
   the namespace: `kubectl create namespace t1` first).

3. **The tenant's etcd**:

   ```shell
   helm repo add clastix https://clastix.github.io/charts
   ```

   ```shell
   helm --kubeconfig ../management/topf/kubeconfig upgrade --install etcd-t1 clastix/kamaji-etcd --version 0.18.1 -n t1 -f etcd-values.yaml --set fullnameOverride=etcd-t1 --set datastore.name=t1 --wait
   ```

4. **The control plane**: `kubectl --kubeconfig ../management/topf/kubeconfig apply -f tenant.yaml`. Ready in
   about 25 s. [`tenant.yaml`](tenant/tenant.yaml) **pins `dataStoreSchema` and `dataStoreUsername`** before the
   first apply; see "Backup and restore" for why.

5. **The tenant's kubeconfig**, from the Secret Kamaji made. Take `super-admin.conf`: `admin.conf` has no rights
   until RBAC exists.

   ```shell
   kubectl --kubeconfig ../management/topf/kubeconfig -n t1 get secret t1-admin-kubeconfig -o jsonpath='{.data.super-admin\.conf}' | base64 -d > kubeconfig && chmod 600 kubeconfig
   ```

6. **A bootstrap token** in the tenant for workers to join with, [`bootstrap-token.yaml`](tenant/bootstrap-token.yaml),
   applied with the tenant's kubeconfig. Give it an expiry. Kamaji creates the join RBAC for it.

7. **Worker configs**: put the token in [`worker-patch.yaml`](tenant/worker-patch.yaml), copy the resolver and
   topology patches from the building blocks into `tenant/patches/` (not Cilium's: Talos refuses its kube-proxy
   document on workers), then [`./make-worker-config.sh`](tenant/make-worker-config.sh). It fetches the tenant's CA
   from the management cluster and writes `worker-<host>.yaml` per worker and a `talosconfig`.
   `worker-patch.yaml` is tracked as a template: do not commit it with the real token in it.

8. **Worker VMs**, with [talos-vm-on-proxmox](../talos-vm-on-proxmox/README.md), then
   `talosctl apply-config --insecure -n <ip> -e <ip> --file worker-<host>.yaml`. A worker joined about 10 s after its
   config was applied.

9. **In the tenant** (its kubeconfig): Cilium from [cilium-on-talos](../cilium-on-talos/README.md) (the base values; leave
   `operator.replicas` at its default for two workers), MetalLB from [lan-load-balancer](../lan-load-balancer/README.md), and
   Proxmox CSI from [proxmox-csi-on-talos](../proxmox-csi-on-talos/README.md) with a token and `controllerVmID` of the
   tenant's own.

Check that `talosctl --talosconfig talosconfig -n <worker> -e <worker> version` answers: that proves the signer.

## Upgrades

| What                           | How                                                                                                            | Measured                                                                                             |
|--------------------------------|----------------------------------------------------------------------------------------------------------------|------------------------------------------------------------------------------------------------------|
| Management cluster, Talos      | `topf upgrade` (drains, one node at a time), then `topf apply --mode no-reboot` for the stored installer image | 6 min 45 s for three nodes; no failed app request; tenant API about 5 s down while its address moved |
| Management cluster, Kubernetes | `talosctl -n <node> -e <node> upgrade-k8s --to <version>`                                                      | 7 min; no failed app or tenant API request; the VIP about 40 s unreachable                           |
| Tenant control plane           | raise `spec.kubernetes.version` in `tenant.yaml` and apply                                                     | 14 s; no failed request                                                                              |
| Tenant worker, kubelet         | `./upgrade-worker.sh <host> --kubelet <version>`                                                               | about 20 s per worker, drain included                                                                |
| Tenant worker, Talos           | `./upgrade-worker.sh <host> --talos <version>`                                                                 | 74 s per worker, reboot included                                                                     |

Each time a tenant's MetalLB address moves between workers (a drain moves it), requests fail for 1-2 s; see
lan-load-balancer, "Making failover quick", for what keeps it that short.

**The VIP follows etcd leadership, not API health:** while the API server restarts on the node that holds it,
the management API is unreachable from outside, about 40 s per Kubernetes upgrade. Clients inside the cluster
(Kamaji) use KubePrism and do not notice; tenants are not affected.

## Backup and restore

[`./backup.sh <dir>`](tenant/backup.sh) writes a snapshot of the tenant's etcd, the Secrets in its namespace and
its TenantControlPlane. [`./restore.sh <dir>`](tenant/restore.sh) rebuilds them on a management cluster with
Kamaji and no such tenant, the same one or another. The output holds every private key of the tenant: keep it
private and off the management cluster.

Tested by deleting Kamaji, the etcd and the tenant's namespace and restoring: the workers reconnected without a
rebuild or a restart, and the app answered 2415 of 2416 probes while the tenant's API was away. What the scripts
handle, each found by that test:

- **The etcd key prefix:** Kamaji stores a tenant under a prefix that defaults to the TenantControlPlane's UID. A
  restored object gets a new UID and finds an empty prefix. Pin `dataStoreSchema` and `dataStoreUsername` before
  the first apply; Kamaji does not change them on an existing tenant.
- **Stale watches and tokens:** restoring etcd rolls its revision back. The kubelets' watches are ahead of it, so
  they do not see new pods, and service account tokens issued after the snapshot are rejected. The script restarts
  the kubelets (pods keep running) and the tenant's system workloads.
- **Finalizers without Kamaji:** with Kamaji gone, its finalizers hold the namespace, the DataStores and a Secret.
  Clear them by hand (`kubectl patch … -p '{"metadata":{"finalizers":null}}'`) when tearing down by force.
- **One restore pod per etcd member:** local-path volumes are bound to their node.

### Moving a tenant to another management cluster

Back up, stop the tenant on the old management cluster (scale Kamaji's controller and the tenant's deployment to
0\), change `networkProfile.address` and the LoadBalancer annotation in the backed-up TenantControlPlane to an address
of the new cluster, restore, then point the workers at it in place:

```shell
talosctl -n <worker> -e <worker> patch mc --mode no-reboot --patch "$(printf 'apiVersion: v1alpha1\nkind: KubeClusterConfig\nendpoint: https://<new address>:6443\n')"
```

and update the signer's `Certificate` to the new address. Kamaji reissues the API server certificate and
`admin.conf` for the new address, not `super-admin.conf`: edit a local copy. Measured: the app kept serving through
the 12 minutes without a control plane; repointing the workers and restarting their system pods cost about 5 s each.

## Failure behaviour

| Event                                      | Effect on the tenant's apps            | Effect on its API                 |
|--------------------------------------------|----------------------------------------|-----------------------------------|
| Management cluster rebooted entirely       | none                                   | down about 2.5 min                |
| Tenant's control plane stopped for 2.5 min | none (MetalLB)                         | down                              |
| A tenant worker drained                    | 1-2 s while the address moves          | none                              |
| A tenant worker frozen or powered off      | about 16 s (MetalLB failure detection) | none                              |
| A management node drained                  | none                                   | about 5 s while its address moves |

## Pitfalls

- **Without talos-csr-signer, Talos workers restart every hour or so.** Each boot waits for `apid`, which waits
  for a certificate only a Talos control plane (or the signer) can sign, and the boot sequence gives up and reboots.
  It looks like a healthy node that rebooted: watch boot IDs. The signer is also what makes `talosctl` work on
  workers. Upstream publishes only `:latest`; pin a build by digest.
- **`talosctl upgrade` on a worker needs `--drain=false`:** its own drain wants a kubeconfig from the Talos API,
  which only control planes serve. The script drains with kubectl first.
- **Cilium's L2 announcer in a tenant gives addresses up** 6 s after the tenant's API goes away. Use MetalLB there.
- **Kamaji publishes weekly edge builds only.** Pin one and plan to move every few weeks; read its release notes,
  since an update can roll every tenant's API servers.
- **The management VIP is not health-checked** (above). Point external tools at it knowing that.
- **An app with one pod per worker needs `maxSurge: 0`** in its rolling update, or the update waits for room that
  never comes, and a PodDisruptionBudget so a drain takes one pod at a time. The tenant's API pods need no such
  setting: with three management nodes the scheduler finds room for the surge.
- **A worker cut off without a shutdown can lose images pulled just before;** wipe its `EPHEMERAL` and let it rejoin
  (talos-vm-on-proxmox, "Pitfalls"). It took 78 s.

## Not covered

- Signing in with OIDC: [kubernetes-oidc-on-talos](../kubernetes-oidc-on-talos/README.md) does it with a Talos
  patch; a Kamaji tenant's API server would need the same `AuthenticationConfiguration` through its
  `TenantControlPlane`.
- Scheduled, off-host backups: `backup.sh` runs by hand.
- GitOps for the management cluster's platform.
- Cluster API: tenants and workers here are made by hand and scripts. Cozystack drives the same parts with Cluster
  API and its Talos bootstrap provider.
- Load: the measurements used a small test app.

## References

- [Kamaji](https://kamaji.clastix.io) and [kamaji-etcd](https://github.com/clastix/kamaji-etcd)
- [talos-csr-signer](https://github.com/clastix/talos-csr-signer)
- [Cozystack](https://cozystack.io), which runs Talos tenants on Kamaji in production
- [Talos VIP](https://docs.siderolabs.com/talos/latest/networking/vip)
