# Tuning a single-node cluster

| Kind          | Building block                                                                                                                                                            |
|---------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Builds on     | [kubernetes-single-node](../kubernetes-single-node/README.md), [cilium-on-talos](../cilium-on-talos/README.md), [proxmox-csi-on-talos](../proxmox-csi-on-talos/README.md) |
| Verified with | Proxmox VE 9.3, Talos 1.14.7, Kubernetes 1.37.2, Cilium 1.20.5, Proxmox CSI chart 0.5.16, Flux 2.10.1, December 2026                                                      |
| Related       | [proxmox-host-cpu-power](../proxmox-host-cpu-power/README.md)                                                                                                             |

Settings that make a one-node cluster quieter when idle and quicker to recover from a restart. Each is optional and
independent of the others. Two of them are only safe because there is one node; they say so.

An idle cluster mostly talks to itself. Most of its API writes are **lease renewals**: every component with leader
election rewrites its lease every 2 s or so to show it is alive, and each renewal is an etcd write, an `fsync` and an
event sent to every watcher. With one node there is never a second candidate, so this is pure overhead, and some
components make it worse: they never hand their lease back when they stop, so their own restart waits out the
whole lease first.

## What it adds up to

The test cluster, idle, five minutes each, with the settings applied one after another:

|                       | Defaults | Longer leases | And the audit policy |
|-----------------------|----------|---------------|----------------------|
| Lease writes          | 3.6/s    | 0.9/s         | 0.9/s                |
| etcd updates          | 3.8/s    | 1.2/s         | 1.2/s                |
| Disk writes in the VM | 24/s     | 14/s          | 13/s                 |
| Data written          | 100 KB/s | 68 KB/s       | 55 KB/s              |
| Disk flushes          | 8.0/s    | 3.9/s         | 4.0/s                |
| CPU, of one core      | 36%      | 34%           | 34%                  |
| Wake-ups in the VM    | 8,400/s  | 7,950/s       | 7,880/s              |

No leader election for the controller-manager and scheduler then removes their renewals too. Its main gain is
recovery time, below. The rest of the CPU is the API server, Cilium, containerd, etcd and the kubelet doing their own
periodic work, which none of these settings touch.

## 1. No leader election for the controller-manager and the scheduler

Copy [`topf/control-plane/02-no-leader-election.yaml`](topf/control-plane/02-no-leader-election.yaml) beside
kubernetes-single-node's patches, then `topf apply --dry-run` and `topf apply --mode no-reboot`. Both static pods
restart within a minute.

The controller-manager does not release its lease when it stops. A restarted one waits out the old lease before it
runs a single controller, and the controller-manager is what keeps Service endpoints current: after a node reboot,
apps are not reachable again until it does.

| Restart                    | With election, 60 s lease | Without election |
|----------------------------|---------------------------|------------------|
| Controller-manager killed  | 60 s                      | 3.4 s            |
| Controller-manager stopped | 94 s                      | 13 s             |
| Scheduler killed           | up to 60 s                | 3.0 s            |

The scheduler does release its lease on a clean stop; it is here because it has no use for one either. What is left
after a crash is the kubelet restarting the static pod, which takes longer each time it crashes again soon after
(24 s on the third crash within minutes).

**Only with one control-plane node.** Two controller-managers without election would both act on every object.
Remove the patch before adding a second control-plane node.

## 2. No leader election for Proxmox CSI

Add [`values-proxmox-csi-single.yaml`](values-proxmox-csi-single.yaml) to proxmox-csi-on-talos's values. Its
attacher, provisioner and resizer never release their leases either, so every restart of the controller pod
(an upgrade of the chart, a node reboot) stopped volumes being attached or created until the old leases ran out:
78 s with 60 s leases. Without election a new volume was bound and its pod running 10.8 s after a restart of the
controller, against 10.1 s with no restart.

Two details in the values file:

- **The chart always passes `--leader-election`.** The values add `--leader-election=false` after it, and the last
  one wins. They also repeat `--default-fstype=ext4`, the chart's default, since a list in values replaces it.
- **No `Recreate`.** Without election an old and a new controller pod must not run side by side, but the chart uses
  the same strategy type for the node DaemonSet, which refuses `Recreate`. `maxSurge: 0` does the same for one
  replica.

Same limit as above: one controller replica.

## 3. Longer leases where the holder hands them back

Some components do release their lease on a clean stop: a restart costs nothing, and only a crash makes the new
process wait. For those, renewing every 15 s instead of every 2 s is cheap:

| Component               | File                                                                                       | After a crash                                                                                             |
|-------------------------|--------------------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------------------------|
| Cilium operator         | [`values-cilium-leases.yaml`](values-cilium-leases.yaml), with cilium-on-talos's           | New LoadBalancer addresses and Gateway changes wait up to 60 s; traffic flows                             |
| Cilium L2 announcements | same file                                                                                  | No wait: on one node the lease is held under the node's name, and the restarted agent took it back in 1 s |
| Flux controllers        | [`flux/kustomization.yaml`](flux/kustomization.yaml), patches over `flux install --export` | Reconciling waits up to 60 s                                                                              |

Measured: a clean restart of the Cilium operator or of a Flux controller handed over in 1 s, and an L2 address
answered all 504 probes through a restart of the Cilium agent.

Lease duration 60 s, renew deadline 40 s, retry every 15 s. These also suit a cluster of several nodes, where the
cost is a failover of up to a minute instead of 15 s.

Not tuned, and better left alone: the node's own lease (a heartbeat every 10 s that decides when a node counts as
down) and the API server's identity lease.

## 4. An audit policy without leases and health checks

Talos logs every API request at the `Metadata` level by default, and on an idle cluster most requests are lease
renewals and health checks. [`topf/control-plane/03-audit-policy.yaml`](topf/control-plane/03-audit-policy.yaml)
keeps everything else. The audit log went from 9.5 to 3.7 KB/s, and the VM's disk from 68 to 55 KB/s. The cost:
lease changes no longer appear in the log.

## 5. No sync writes on the system disk

etcd calls `fsync` after every write, and almost all of its writes on an idle cluster are lease renewals. On ZFS each
`fsync` is a commit to the intent log in the main pool, so a small write reaches the SSD twice: once in the log and
once in place. Over the life of the test cluster's system disk, the intent log took 0.95 bytes for every byte of
data.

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

## 6. After removing CRDs, restart the controller-manager

The controller-manager keeps watching the resources of a CRD that has been deleted, and asks again every few
seconds; the test cluster made 27 such requests a minute for CRDs removed earlier, each answered "not found".
A restart stops them. The controller-manager is a static pod, so deleting its pod in Kubernetes does not restart
it; restart its container through Talos (the ID is the first column):

```shell
talosctl -n 192.168.1.120 -e 192.168.1.120 containers --namespace cri | grep kube-controller-manager
talosctl -n 192.168.1.120 -e 192.168.1.120 restart --namespace cri <id>
```

Without leader election (section 1) this costs a few seconds of controllers not running.

## 7. A quicker start

After a reboot most of the time goes to waiting, not to work. Two files cut it; use both:

- **[`topf/control-plane/05-static-pod-check.yaml`](topf/control-plane/05-static-pod-check.yaml)**, applied like
  section 1. The kubelet looks for the control plane's static pods once, just before Talos offers them, and then not
  again for 20 s. Now it looks every second.
- **[`values-cilium-start.yaml`](values-cilium-start.yaml)**, with cilium-on-talos's values. It has two settings:
  - **A 5 s Envoy timeout instead of 30 s.** With Gateway API on, every pod's network waits for Envoy, and Envoy
    waits for the Gateway's backends, which are among those pods. Only the timeout ends that.
  - **A higher limit on new pod networks.** Cilium sets up 4 at a time and refuses the rest after 15 s
    (`429 putEndpointIdTooManyRequests`). The kubelet retries with growing delays, which cost CoreDNS, CSI and Flux
    another minute or two. It does not happen on every start.

Measured from `qm start` until every pod was ready, each row added to the one above, one run per number:

| Settings                | Test cluster | Pods refused a network | Cluster with an app and PostgreSQL |
|-------------------------|--------------|------------------------|------------------------------------|
| Defaults                | 205 s, 292 s | 0, several             | 339 s                              |
| Static pod check at 1 s | 278 s        | 14                     | not measured                       |
| Higher network limit    | 199 s        | 0                      | not measured                       |
| 5 s Envoy timeout       | 116 s, 117 s | 0                      | 116 s                              |

The 292 s and 339 s starts came right after a reboot of the Proxmox host, with other guests starting too.

**What it costs.** The Gateway answers 503 while its backends start: for about 13 s on the test cluster, and until
each app was ready on the other. Kubernetes network policies held: a pod under a default-deny policy never answered
in 143 probes through a start. L7 policies, which Envoy itself enforces, were not tested.

What can still take longer is Flux's source-controller, which may wait out its own 60 s lease from before the
restart. Only syncing waits for it.

## Not measured yet

How much these settings shorten the app outage of a Talos upgrade (2 min 26 s in
kubernetes-single-node's "Upgrades", measured with every default). Leader election alone was up to a minute of it.

## Pitfalls

- **`sync=disabled` set on a single zvol does not last.** Recreating the disk, moving it to another storage, cloning
  the VM or migrating it to another node makes a new zvol, which takes its setting from the dataset it lands in.
  Hence the separate storage: a disk on `local-zfs-nosync` keeps the property, and one moved off it loses it.
- **A lease from a component that no longer runs stays.** Nothing deletes it; it costs nothing, and the leases of a
  component without election stay too, no longer renewed. Delete them by hand if they confuse.
- **Both "no election" settings break silently on a second node.** Nothing refuses them; two copies just run. Keep
  them in the single-node patches, not in shared ones.

## References

- [Kubernetes leases](https://kubernetes.io/docs/concepts/architecture/leases/)
- [kube-controller-manager flags](https://kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/)
- [Talos KubeAuditPolicyConfig](https://docs.siderolabs.com/talos/latest/reference/configuration/)
- [Kubernetes audit policy](https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/)
- [OpenZFS `sync` property](https://openzfs.github.io/openzfs-docs/man/master/7/zfsprops.7.html)
