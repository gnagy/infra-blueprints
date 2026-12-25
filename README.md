# Infra blueprints

Write-ups of infrastructure setups that were built, measured and run on a Proxmox homelab, made general enough to
follow on someone else's. Each one is self-contained: what it is for, how it fits together, the files it uses, the
commands in order, how it behaves when things fail, and the traps found the hard way.

They are homelab-scale: one or a few Proxmox hosts, choices made for a lab, and measurements from a single machine
with test workloads. Read them as tested starting points and as a record of what went wrong, not as production
sizing or guarantees.

A blueprint links only to other blueprints in this repository and to upstream documentation.

## Index

| Blueprint                                                                      | Kind           | What it gives you                                                                             |
|--------------------------------------------------------------------------------|----------------|-----------------------------------------------------------------------------------------------|
| [kubernetes-single-node](kubernetes-single-node/README.md)                     | Setup          | A one-VM Talos Kubernetes cluster: simple, cheap, minutes of downtime per upgrade             |
| [kubernetes-hosted-control-planes](kubernetes-hosted-control-planes/README.md) | Setup          | Many clusters whose control planes run as pods on one 3-VM management cluster (Kamaji)        |
| [kubernetes-single-node-tuning](kubernetes-single-node-tuning/README.md)       | Building block | Quieter idle and quicker restarts for a one-node cluster: leases, audit log, sync writes      |
| [kubernetes-oidc-on-talos](kubernetes-oidc-on-talos/README.md)                 | Building block | People sign in with the identity provider; kubectl and web UIs act as them, RBAC by group     |
| [kubernetes-naming-and-labels](kubernetes-naming-and-labels/README.md)         | Building block | One cluster name across every system, app and database names, labels, hostnames, environments |
| [talos-vm-on-proxmox](talos-vm-on-proxmox/README.md)                           | Building block | Talos VMs on Proxmox: the image, the VM, its address and its data disk                        |
| [cilium-on-talos](cilium-on-talos/README.md)                                   | Building block | Cilium as CNI and kube-proxy replacement on Talos                                             |
| [local-path-on-talos](local-path-on-talos/README.md)                           | Building block | Node-local volumes on a dedicated data disk                                                   |
| [proxmox-csi-on-talos](proxmox-csi-on-talos/README.md)                         | Building block | Volumes as Proxmox disks that follow pods between VMs, with a scoped API token                |
| [lan-load-balancer](lan-load-balancer/README.md)                               | Building block | LoadBalancer addresses on a flat LAN: Cilium L2, MetalLB L2 or BGP, and which when            |
| [proxmox-host-cpu-power](proxmox-host-cpu-power/README.md)                     | Building block | Lower idle power on a Proxmox host running Kubernetes VMs, and its latency cost               |
| [s3-over-plain-files](s3-over-plain-files/README.md)                           | Building block | An S3 endpoint over existing NAS directories, opt-in buckets, read-only enforced twice        |
| [s3-sso-with-oidc](s3-sso-with-oidc/README.md)                                 | Building block | One S3 account store for many gateways; people sign in to the WebUI with OIDC                 |

A **setup** is followed from start to finish and ends in something running. A **building block** is one piece
that several setups use; a setup links to it at the step where it is needed instead of repeating it.

## Conventions

- **One folder per blueprint**, named for what it builds. `README.md` is the blueprint; files beside it are the
  manifests, values, patches and scripts it uses, ready to copy.
- **Each README starts with a header table**: kind, what it builds on, and what it was verified with (versions
  and date). Versions move fast; the verified ones are known to work together, not a minimum.
- **An example network** stands in for yours everywhere, so values line up across blueprints:

  | Example                | Value                                                     |
  |------------------------|-----------------------------------------------------------|
  | LAN, gateway, DNS      | `192.168.1.0/24`, gateway and resolver `192.168.1.1`      |
  | Proxmox node           | `pve1`, at `192.168.1.10`, SSH as `root`                  |
  | Proxmox storage        | `local-zfs` for VM disks, `local` for imported images     |
  | DNS domain             | `lab.example.com`                                         |
  | Kubernetes node range  | `192.168.1.120`-`.135`, the VM ID equal to the last octet |
  | LoadBalancer addresses | `192.168.1.136`-`.159`, in blocks of four per cluster     |

  Replace them consistently. Scripts take them from variables at their top.
- **Secrets never appear in files.** Commands create them from their source straight into the cluster
  (`… | kubectl create secret … --from-file=x=/dev/stdin`), and generated secret files (Talos secrets bundles,
  kubeconfigs, backups) are written mode 600 and kept out of version control.
- **Measured numbers** come from a test on one Proxmox host with probes twice to five times a second. They show
  orders of magnitude and what to expect, not guarantees.

## Adding a blueprint

Write it for someone who has never seen the original setup: no host names, addresses, accounts or paths from it.
When a second blueprint would repeat a part of an existing one, move that part into a building block and link
to it from both.

## License

[Apache License 2.0](LICENSE).
