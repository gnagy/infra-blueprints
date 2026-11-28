# LoadBalancer addresses on a flat LAN

| Kind          | Building block                                                                                                                                   |
|---------------|--------------------------------------------------------------------------------------------------------------------------------------------------|
| Builds on     | A cluster with Cilium ([cilium-on-talos](../cilium-on-talos/README.md))                                                                          |
| Verified with | Cilium 1.20.5, MetalLB 0.16.2, Traefik chart 43.0.0, Kubernetes 1.37, November 2026                                                              |
| Used by       | [kubernetes-single-node](../kubernetes-single-node/README.md), [kubernetes-hosted-control-planes](../kubernetes-hosted-control-planes/README.md) |

A Service of type `LoadBalancer` gets an address on the LAN, and one node answers ARP for it. Which component
picks that node decides how the address behaves when nodes fail and, less obviously, when the cluster's API is
down.

## Choosing

|                               | Cilium L2 announcements      | MetalLB L2                    | BGP to the router                          |
|-------------------------------|------------------------------|-------------------------------|--------------------------------------------|
| Picks the announcing node by  | a lease in the cluster's API | memberlist among its speakers | every node announces; the router chooses   |
| Address while the API is down | **given up** within seconds  | kept                          | kept (by design; not measured here)        |
| A drained node                | address moves, 1-2 s         | address moves, 1-2 s          | route withdrawn                            |
| A crashed node                | about 17 s (lease)           | about 16 s (memberlist)       | the BGP hold timer                         |
| Extra components              | none                         | controller, speakers, CRDs    | none in the cluster; peering on the router |

- **Cilium's announcer** fits a cluster whose API is up whenever its nodes are: a single-node cluster, or a
  cluster with its own highly available control plane.
- **MetalLB** fits a cluster whose workers keep serving while its API is away: hosted control planes
  ([kubernetes-hosted-control-planes](../kubernetes-hosted-control-planes/README.md)), where the API runs elsewhere and can be
  down for maintenance. Measured: with the API down for 2.5 minutes, 692 of 692 requests through a MetalLB address
  succeeded. Through a Cilium address, the announcing node gave the address up 6 s after the API went away, and
  clients' ARP caches hid that for about another minute.
- **BGP** suits a router that peers: both nodes active, no ARP failover, nothing tied to the API. It needs routing
  configuration on the gateway; consider it when that is available.

## Cilium L2

Add [`cilium/values-l2.yaml`](cilium/values-l2.yaml) to the Cilium install, then the pool and announcement policy,
[`cilium/lb-pool.yaml`](cilium/lb-pool.yaml). A Service asks for a specific address with the annotation
`lbipam.cilium.io/ips: <address>`. The pool's kinds exist only once Cilium's operator has registered them, so on a
fresh cluster applying the pool can fail once and succeed a moment later.

## MetalLB L2

```shell
helm repo add metallb https://metallb.github.io/metallb
```

```shell
kubectl create namespace metallb-system && kubectl label ns metallb-system pod-security.kubernetes.io/enforce=privileged
```

```shell
helm upgrade --install metallb metallb/metallb --version 0.16.2 -n metallb-system -f metallb/values.yaml --wait
```

```shell
kubectl apply -f metallb/pool.yaml
```

[`metallb/values.yaml`](metallb/values.yaml) turns off the bundled BGP backend. Do not keep a Cilium pool in the
same cluster: both would hand out addresses. A Service asks for an address with \`metallb.io/loadBalancerIPs:

<address>`.

## Making failover quick

The announcer moves the address; whether requests notice depends on what runs behind it. For an ingress proxy
(Traefik here) with two replicas on two nodes:

- **`externalTrafficPolicy: Local`** on its Service: only a node with a ready proxy announces, so traffic never
  lands on a node whose proxy is gone.
- **One replica per node** (required pod anti-affinity) and a **PodDisruptionBudget** of `minAvailable: 1`, with an
  update strategy of `maxSurge: 0, maxUnavailable: 1`. With a surge and one replica per node, a rolling update waits
  forever for room.
- **A pre-stop delay** of a few seconds (`lifecycle.preStop.sleep.seconds: 5`), so the old proxy keeps serving while
  the address moves.
- **Fast failure to dead backends:** a short dial timeout (1 s) and a retry in the proxy, so a request to a pod on a
  frozen node moves on before that pod's endpoint is withdrawn.
- **The apps behind it need the same care:** a PodDisruptionBudget, and spread across nodes with
  `topologySpreadConstraints` that include `matchLabelKeys: [pod-template-hash]`; without it a rolling update can
  leave every new pod on one node.
- **Optionally a shorter node grace period** (`--node-monitor-grace-period=20s` on the controller manager), so pods on
  a silent node leave Service endpoints after 20 s instead of about 50 s.

With these, draining a node cost 1-2 s of failed requests (the moment the address moves), and a frozen node about
16 s.

## References

- [Cilium L2 announcements](https://docs.cilium.io/en/stable/network/l2-announcements/)
- [MetalLB](https://metallb.io/)
