# CPU power on a Proxmox host

| Kind          | Building block                                                                                                                                                                                                                |
|---------------|-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| Builds on     | Proxmox VE on an Intel CPU with the `intel_pstate` driver and hardware P-states (HWP)                                                                                                                                         |
| Verified with | Proxmox VE 9.3 (kernel 7.0), Intel Core i7-12700K, November 2026                                                                                                                                                              |
| Related       | [kubernetes-single-node](../kubernetes-single-node/README.md), [kubernetes-hosted-control-planes](../kubernetes-hosted-control-planes/README.md), [kubernetes-single-node-tuning](../kubernetes-single-node-tuning/README.md) |

How to bring an always-on Proxmox host's idle power back down after adding VMs that are never truly idle, such
as Kubernetes nodes, and what it costs in latency. One setting did almost all of it: the CPU frequency policy.

## Why idle Kubernetes VMs cost power

A Kubernetes node with no work still wakes up thousands of times a second. The control plane checks that nothing
has changed rather than waiting to be told, and every check is a wakeup:

- **On every node:** the kubelet lists all containers about once a second and runs each pod's probes, usually
  every 10 s; the CNI agent runs dozens of timed loops; the node renews its lease every 10 s.
- **On control-plane nodes as well:** the etcd leader sends each follower a heartbeat every 100 ms, and every
  controller with leader election renews a lease every 2 s or so. Each renewal is an etcd write and an `fsync`,
  which the API server then sends to every watcher.
- **Under all of it:** nearly every one of these programs is written in Go, and each Go process has its own
  timers, background thread and garbage collector. Their wakeups don't line up.

Each guest wakeup reaches the host: a vCPU that halts wakes again on a timer interrupt on the physical core behind
it. On the test host, four small clusters (eight idle VMs) gave about 2,000 timer interrupts a second per thread,
one every half millisecond. The kernel only puts a core into a deep sleep state when it expects the core to stay
idle long enough to repay the cost of getting in and out, so at that rate it chose the shallowest state, C1,
85% of the time, and deep states almost never. The package as a whole never slept.

The Proxmox default made each wakeup expensive: the `performance` governor with the energy/performance preference
(EPP) `performance` ran every short burst of work at 3.75 GHz. The wakeups cannot be removed without removing
nodes, but they can be run slowly. Inside a cluster, fewer lease renewals remove some of them:
[kubernetes-single-node-tuning](../kubernetes-single-node-tuning/README.md).

## The setting

With `intel_pstate` the CPU picks its own clock (HWP); the governor and EPP tell it how eagerly. `powersave` does
not pin the clock low: the CPU still speeds up under load. EPP is a hint from `performance` through
`balance_performance` and `balance_power` to `power`.

Read the current policy:

```shell
cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_driver | sort | uniq -c
cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor | sort | uniq -c
cat /sys/devices/system/cpu/cpu*/cpufreq/energy_performance_preference | sort | uniq -c
cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_available_preferences
```

Try one at runtime. It lasts until the next reboot:

```shell
for c in /sys/devices/system/cpu/cpu[0-9]*/cpufreq; do
  echo powersave > $c/scaling_governor
  echo balance_performance > $c/energy_performance_preference
done
```

Set the governor first: changing it can reset EPP.

## What it measured

Measured on one host with 20 threads, eight idle Talos VMs and about ten other guests running. Power is the
wall plug, averaged over 8 minutes; latency is 100 HTTPS requests from the host to an app behind an ingress
controller in one of the clusters, as median / p95:

| Governor / EPP                      | Wall   | CPU package | Clock while busy | New connection after a pause | One open connection |
|-------------------------------------|--------|-------------|------------------|------------------------------|---------------------|
| `performance` / `performance`       | 75.5 W | 27.3 W      | 3.75 GHz         | 3.9 / 4.9 ms                 | 0.3 / 0.4 ms        |
| `powersave` / `balance_performance` | 53.4 W | 11.0 W      | 1.6 GHz          | 6.3 / 15.9 ms                | 0.3 / 0.5 ms        |
| `powersave` / `balance_power`       | 47.8 W | 7.4 W       | 1.0 GHz          | 18.3 / 22.8 ms               | not measured        |

The same host drew about 45 W before the Kubernetes VMs existed.

- **The saving comes from the clock, not from deeper sleep.** Time in C6 went down, not up; the cores were busy
  longer at a far lower clock, which costs much less energy for the same work.
- **The latency cost falls on short bursts after idle.** A new TLS connection is a few milliseconds of CPU work,
  too short for the clock to rise before it is done. Back to back, `balance_performance` stayed close to
  `performance` (4.3 against 3.6 ms median); after a pause of 10 ms or more the p95 rose to 13-17 ms. So the
  cores drop their clock again within about 10 ms.
- **Traffic on an open connection is unaffected** with `balance_performance`: requests on it need almost no CPU.
  Browsers, media streams and Kubernetes watches keep their connections open. Health checks and scripts that
  open a connection for each request pay the extra milliseconds.
- **`balance_power` barely raises the clock even back to back** (12.4 ms median with no gap), so it slows every
  new connection about 4 times for another 6 W.

`balance_performance` is the trade worth taking for a lab host: most of the saving, a few milliseconds on new
connections. Measure your own: [`measure.sh`](measure.sh) prints the policy, turbostat's package power, busy time,
clock and sleep states, the timer interrupt rate, and latency to a URL by gap between requests. It needs
`turbostat` (`apt install linux-cpupower`) and runs on the host as root; the wall reading has to come from a
metered plug.

```shell
./measure.sh https://192.168.1.136/ 300
```

## Making it persistent

[`cpu-power.service`](cpu-power.service) applies the policy at boot. Stopping it puts `performance` back:

```shell
scp cpu-power.service root@192.168.1.10:/etc/systemd/system/
ssh root@192.168.1.10 "systemctl daemon-reload && systemctl enable --now cpu-power"
```

Undo it with `systemctl disable --now cpu-power`.

## What did not help

- **KVM halt polling off.** KVM spins on a halted vCPU for up to 200 µs (`/sys/module/kvm/parameters/halt_poll_ns`)
  in case it wakes again soon. Setting it to 0 on top of `powersave` changed the wall reading by 2 W, within the
  noise. It is left at its default.

## Not measured here

Each of these removes wakeups rather than making them cheaper, so it would add to the saving above:

- **The Talos console dashboard.** It redraws once a second and was the busiest process on idle Talos workers.
  The kernel argument `talos.dashboard.disabled=1`, in the image schematic
  ([talos-vm-on-proxmox](../talos-vm-on-proxmox/README.md)), turns it off.
- **Slower etcd heartbeats.** A longer heartbeat interval and election timeout mean fewer wakeups on control-plane
  nodes and slower failure detection.
- **Fewer nodes.** Each idle Talos VM cost a steady 10-30% of one core. The node count matters more than what runs
  on the nodes.
- **BIOS settings.** Package C-states and PCIe power management (ASPM) are often limited or off by default.
- **AMD CPUs.** The `amd-pstate` driver in active mode offers the same governor and EPP files; the trade-off is
  likely similar, but it has not been measured.
