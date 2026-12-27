# Cilium on Talos

| Kind          | Building block                                                                                                                                   |
|---------------|--------------------------------------------------------------------------------------------------------------------------------------------------|
| Builds on     | A Talos cluster ([talos-vm-on-proxmox](../talos-vm-on-proxmox/README.md))                                                                        |
| Verified with | Talos 1.14.7, Kubernetes 1.37, Cilium 1.20.5, Gateway API 1.6.3, November 2026                                                                   |
| Used by       | [kubernetes-single-node](../kubernetes-single-node/README.md), [kubernetes-hosted-control-planes](../kubernetes-hosted-control-planes/README.md) |

Cilium as the cluster's network: pod networking, Services without kube-proxy, and optionally a Gateway API entry
point and LAN addresses for LoadBalancer Services.

## Machine config

Two patches, applied to every node before the cluster is created:

- [`patches/no-cni.yaml`](patches/no-cni.yaml): no Flannel.
- [`patches/no-kube-proxy.yaml`](patches/no-kube-proxy.yaml): no kube-proxy.

Nodes are `NotReady` until Cilium runs. Talos waits quietly for about ten minutes and then logs loudly; that is
expected while the CNI is missing.

## Install

```shell
helm repo add cilium https://helm.cilium.io
```

```shell
helm upgrade --install cilium cilium/cilium --version 1.20.5 -n kube-system -f values.yaml --wait
```

[`values.yaml`](values.yaml) is the base: kube-proxy replacement, the API through **KubePrism** (Talos's
per-node load balancer on `localhost:7445`, so Cilium works before any Service does and needs no fixed API
address), and the cgroup and capability settings Talos requires. Set `operator.replicas` to 1 on a single node.

Nodes turn Ready within a minute.

### Options

- **Gateway API on the node's address**, [`values-gateway.yaml`](values-gateway.yaml): Envoy listens on each node's
  own port 80, so a proxy in front of the cluster forwards to the node and no LoadBalancer address is needed. Install
  the CRDs first, since Cilium looks for them when it starts (server-side, they are too big for the last-applied
  annotation):

  ```shell
  kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.3/standard-install.yaml
  ```

  Then add `-f values-gateway.yaml` to the install. Cilium 1.20 supports Gateway API 1.6.

- **LoadBalancer addresses on the LAN** (L2 announcements): see [lan-load-balancer](../lan-load-balancer/README.md), which
  also says when Cilium's announcer is the wrong choice.

## After a reboot

Every pod's network waits for Cilium's Envoy after a node reboots: about **30 s**, Envoy's
`initialFetchTimeoutSeconds` default. With Gateway API on, Envoy waits for the Gateway's backends, whose pods wait for
Envoy, until that timeout. Meanwhile Cilium can refuse the other pods a network, and their retries take another minute
or two. On a single-node cluster this adds to every upgrade's outage.

[kubernetes-single-node-tuning](../kubernetes-single-node-tuning/README.md), "A quicker start", has the settings
against both, with measurements and what they cost.

## Pitfalls

- **`operator.replicas: 1` on a multi-node cluster** gives up the operator's redundancy: LoadBalancer address
  allocation and other operator work pause while its only pod moves. Leave the default there.
- **A Helm upgrade that times out on `--wait`** can leave the release marked failed although the new pods are
  coming up, for example when old agent pods are slow to terminate. Check the pods, then rerun the same command so
  the release is marked deployed.
- **The operator can switch Gateway API off for good** (Cilium 1.20.5 and earlier). It checks for the Gateway API
  CRDs once, at start. If the API server answers that check with an error Cilium does not count as transient, it
  logs `Required GatewayAPI resources are not found` and runs on without its Gateway controller. Through KubePrism,
  a restarting API server shows up as EOF, which is one of those errors. Existing routes keep working; new and
  changed routes, and Gateway certificates, are silently ignored. With one control-plane node, every API server
  restart (a config change, a Kubernetes upgrade, a reboot) opens the window, and it was reproduced by killing the
  API server and the operator together: two times in three. A restart of the operator fixes it. Until a release
  carries the fix, [`gateway-watch.yaml`](gateway-watch.yaml) does that by itself. It follows the operator's log
  rather than polling, restarts it when the line appears and the CRDs exist, at most once every 5 minutes, and
  costs one idle pod. Delete it after upgrading. Upstream:
  [cilium#48083](https://github.com/cilium/cilium/issues/48083), fix
  [cilium#49559](https://github.com/cilium/cilium/pull/49559).
- **Behind a TLS-terminating proxy, Envoy rewrites `X-Forwarded-Proto` to `http`.** With the default
  `gatewayAPI.xffNumTrustedHops: 0` it trusts no forwarded header and sets the scheme of its own listener, so apps
  that build absolute URLs (sign-in redirects) produce `http://<host>:443/…`. Host and port come through intact.
  `xffNumTrustedHops: 1` ([`values-gateway.yaml`](values-gateway.yaml)) trusts the proxy. The setting is global,
  for every Gateway, and a client that reaches the node directly can then forge the `X-Forwarded-*` headers; that
  matters only to apps deciding on them (IP allowlists, audit). The alternatives: HTTPS from the proxy to the
  Gateway, where Envoy sets `https` itself (true scheme, but other headers still forgeable), or limiting who
  reaches the node (a host firewall). Checked with a pod that echoes its request headers.

## References

- [Deploying Cilium on Talos](https://docs.siderolabs.com/kubernetes-guides/cni/deploying-cilium)
- [Cilium kube-proxy replacement](https://docs.cilium.io/en/stable/network/kubernetes/kubeproxy-free/)
