# Talos VMs on Proxmox

| Kind          | Building block                                                                                                                                   |
|---------------|--------------------------------------------------------------------------------------------------------------------------------------------------|
| Builds on     | Proxmox VE with ZFS storage                                                                                                                      |
| Verified with | Proxmox VE 9.3, Talos 1.14.6 and 1.14.7, November 2026                                                                                           |
| Used by       | [kubernetes-single-node](../kubernetes-single-node/README.md), [kubernetes-hosted-control-planes](../kubernetes-hosted-control-planes/README.md) |

How to make Talos Linux VMs on Proxmox that boot straight into maintenance mode with a static address, ready for
a machine config: the image, the VM, the address, an optional data disk, and the console.

## The image

Talos images come from the [Image Factory](https://factory.talos.dev), built to a *schematic* that lists kernel
arguments and system extensions. [`schematic.yaml`](schematic.yaml) adds the QEMU guest agent, a serial console
and the interface name `eth0`. Its ID is a hash of its content, so the same file always gives the same ID:

```shell
curl -s -X POST --data-binary @schematic.yaml https://factory.talos.dev/schematics | jq -r .id
```

Use the **nocloud** image: it reads the address from Proxmox's cloud-init drive. Proxmox downloads it itself, into
storage that allows the `import` content type, and VMs use it without unpacking:

```shell
SCHEMATIC_ID=<id> TALOS_VERSION=v1.14.7 ./download-image.sh
```

**Upgrades must use the matching installer:** `factory.talos.dev/nocloud-installer/<schematic-id>:<version>`. A
machine config generated for the `metal` platform names the metal installer, and a node upgraded with it loses
its cloud-init address handling.

## The VM

[`create-vm.sh`](create-vm.sh) makes and starts one VM. What matters in it:

- **UEFI without Secure Boot** (`--bios ovmf`, `pre-enrolled-keys=0`). Talos's standard images are not signed for
  Secure Boot, and with Microsoft's keys enrolled the firmware refuses its bootloader.
- **The system disk imported** from the image (`import-from=`), then resized: Talos grows its partitions to fill
  it at first boot.
- **No memory ballooning** (`--balloon 0`): Kubernetes sizes by what the node reports.
- **`--cpu host`**, for the instruction sets current images expect.
- **The address on a cloud-init drive** (`--ipconfig0`, `--nameserver`). Talos keeps using it after a machine
  config is applied, so no network patch is needed. The search domain it ignores, hence
  [`patches/resolver.yaml`](patches/resolver.yaml).
- **A serial console** (`--serial0 socket`): `qm terminal <vmid>` shows Talos's boot log and error messages when
  its API is unreachable, which is when it matters.
- **The VM ID equal to the address's last octet**, a convention that keeps them from drifting apart.

```shell
VMID=120 NAME=k1 IMAGE=local:import/talos-1.14.7-<id8>-nocloud-amd64.qcow2 CORES=4 MEMORY=8192 DISK=32 ./create-vm.sh
```

The VM answers on the Talos API in **maintenance mode** about 25 s later. In that mode it accepts a machine config
from anyone on the network, so apply one straight away.

## The data disk

Talos grows its `EPHEMERAL` partition (`/var`) over the whole system disk at first boot, and the kubelet sees
`/var/mnt` read-only except where a Talos *user volume* is mounted. Storage that lives on the node, such as
[local-path-on-talos](../local-path-on-talos/README.md), therefore needs a disk of its own: `DATA_DISK=<GiB>` adds one.

It gets a **fixed WWN** (`wwn=0x5000c0de00000001`, the same on every VM), so the Talos volume config can select it
exactly. "Any non-system disk" is not enough: [proxmox-csi-on-talos](../proxmox-csi-on-talos/README.md) hot-plugs its
volumes as disks too, and a node without its data disk could claim one of them. A data disk can also be added to a
running VM (`qm set <vmid> --scsi1 …` as in the script) and kept across a rebuild: detach it, rename the zvol, and
attach it to the new VM before its first boot.

## Patches every node needs

- [`patches/hostname.yaml`](patches/hostname.yaml): a fixed hostname, one per node.
- [`patches/resolver.yaml`](patches/resolver.yaml): the search domain.

Talos 1.14 splits the machine config into one document per area (`HostnameConfig`, `KubeNodeConfig`, …) and
refuses the old `v1alpha1` fields next to their new documents, so patches target the documents. Check a rendered
config with `talosctl validate --config <file> --mode metal`.

## Pitfalls

- **A Talos *reboot* is kexec by default:** Proxmox's VM uptime does not reset, and a guest that restarts on its
  own looks healthy from Proxmox. Watch the node's boot ID in Kubernetes, or the serial console.
- **A hard power-off can damage images pulled shortly before it** (seen as containers failing with SIGSEGV on that
  node only). Wipe the node's `EPHEMERAL` and let it rejoin:
  `talosctl reset --system-labels-to-wipe EPHEMERAL --reboot --graceful=false`. It keeps its machine config, which
  lives on a separate partition.
- **`qm` over SSH runs in root's login shell** on the Proxmox host. If that is zsh, unquoted variables do not split
  into words; the script runs `bash -s` remotely for that reason.

## References

- [Talos on Proxmox](https://docs.siderolabs.com/talos/latest/platform-specific-installations/virtualized-platforms/proxmox)
- [Image Factory](https://github.com/siderolabs/image-factory)
