# Naming and labelling a lab's Kubernetes clusters

| Kind          | Building block                                                                                                   |
|---------------|------------------------------------------------------------------------------------------------------------------|
| Builds on     | Nothing; it applies to every other blueprint here                                                                |
| Verified with | Two Talos clusters with Argo CD 3.6.3, Flux 2.10, CloudNativePG (chart 0.29.2), external-dns 1.24, December 2026 |
| Related       | [kubernetes-oidc-on-talos](../kubernetes-oidc-on-talos/README.md) ("Naming": issuers, clients, kubeconfigs)      |

Names a lab picks once and then lives with: what a cluster is called in the systems around it, what an app and its
database are called inside it, which labels say what a workload is, and how hostnames carry the cluster. Each is a
**default with its reason**, so a case the reason does not fit can depart from it knowingly. Two are firmer,
because getting them wrong breaks something or cannot be undone: hostnames stay a single label, and a
CloudNativePG cluster's name is permanent.

The examples use the clusters `k1` (the main one) and `k2`, the domain `lab.example.com` with apps under
`apps.lab.example.com`, and an app `shop` with a PostgreSQL database.

## One cluster name, everywhere

A cluster's short name (`k1`) is the key to everything made for it outside the cluster. Using the same name in
each system makes a new cluster a checklist, and removing one a search for the name:

| Where                                  | Name                              | Example                           |
|----------------------------------------|-----------------------------------|-----------------------------------|
| Proxmox pool for its VMs and volumes   | `k8s-<cluster>`                   | `k8s-k1`                          |
| Proxmox CSI user                       | `kubernetes-csi-<cluster>@pve`    | `kubernetes-csi-k1@pve`           |
| DNS update key (TSIG) and its ACL      | `<cluster>`                       | `k1`                              |
| external-dns owner ID (`txtOwnerId`)   | `<cluster>`                       | `k1`                              |
| Edge proxy's route watcher, if any     | `<watcher>@<cluster>`             | `traefik-routes@k1`               |
| OIDC clients at the identity provider  | `k8s-<cluster>-<app>`             | `k8s-k1-kubectl`, `k8s-k1-argocd` |
| Kubeconfig cluster, user and context   | `<cluster>`, `<issuer>@<cluster>` | `k1`, `lab-authelia@k1`           |
| Deploy keys on a Git host              | `<cluster> <tool> (read-only)`    | `k1 argocd (read-only)`           |
| Telemetry it ships (once there is any) | label `cluster=<cluster>`         | `cluster="k1"`                    |

- **Short, lowercase, one word.** The name ends up in DNS labels, Proxmox IDs, key names and Kubernetes objects,
  which all accept `[a-z0-9-]` and not much else.
- **A credential per cluster, named after it.** Each cluster gets its own DNS key, CSI user, OIDC clients and deploy
  keys, so one cluster's leak or teardown revokes that cluster alone, and the name says which one to revoke.
- **The owner ID keeps clusters out of each other's records.** external-dns deletes only records whose ownership
  TXT carries its own ID; two clusters writing one zone with the same ID would delete each other's names.

## Hostnames

Apps are published as **one label under the apps domain**: `<name>.apps.lab.example.com`.

- **Why one label (firm):** a wildcard certificate `*.apps.lab.example.com` covers exactly one label, and an edge
  proxy that publishes routes from untrusted clusters can check the shape of a name before taking it. A dotted
  name like `argocd.k2.apps…` needs a certificate of its own.
- **Default:** the main cluster's apps get the bare name (`argocd`, `shop`); every other cluster's get
  `<app>-<cluster>` (`argocd-k2`, `shop-k2`). The main cluster's names are the ones people type; a second
  cluster's say where they lead. If no cluster is clearly the main one, suffix every cluster's names from the start:
  renaming the main cluster's apps later changes every bookmark and every OIDC redirect URI.
- Several environments on one cluster: see "Environments" below.

## Apps and their parts

Every workload of an app starts with the app's name, so they sort together in any listing:

| Object                                           | Name                                  | Example                                           |
|--------------------------------------------------|---------------------------------------|---------------------------------------------------|
| Namespace                                        | `<app>`                               | `shop`                                            |
| The app (Deployment, Service, route, ConfigMap…) | `<app>`                               | `shop`; pods `shop-<hash>-<hash>`                 |
| Its database                                     | `<app>-<engine>`                      | `shop-postgres`; pods `shop-postgres-1`           |
| A second database                                | `<app>-<engine>-<purpose>`            | `shop-postgres-reporting`                         |
| Other parts                                      | `<app>-<component>`                   | `shop-worker`, `shop-redis`                       |
| Argo CD Application or Flux HelmRelease          | the name of what it deploys           | `shop`, `shop-postgres`                           |
| Values files beside them                         | `<component>.values.yaml`             | `app.values.yaml`, `postgres.values.yaml`         |
| Platform tools                                   | the tool's name, in its own namespace | `argocd/argocd-server`, `external-dns`            |
| Secrets made by hand                             | `<consumer>-<purpose>`                | `headlamp-oidc`, `external-dns-tsig`, `repo-shop` |

- **The app keeps its bare name; its parts get suffixes.** It is what Helm charts with a bundled database do
  (`<release>` and `<release>-postgresql`), and it leaves the app's Service and route alone when a part is added.
  `<app>-app` is a valid alternative where every workload should state its component; it costs nothing at the
  start and a rename of the Service and route later.
- **The database is named after its engine**, `-postgres` rather than `-db`: it says what runs there, and a second
  one fits as `-postgres-<purpose>`.
- **Controllers add suffixes; you choose only the part in front.** A Deployment's pods get `-<replicaset hash>-<pod
  hash>`, a CloudNativePG cluster's instances `-1`, `-2`, and its Services `-rw`, `-ro`, `-r`.
- **The database and role inside PostgreSQL are separate from the cluster's name.** Dumps, connection URLs and
  `ALTER … OWNER TO` statements carry them, often from before the cluster existed. A chart that derives them from
  the cluster name ties the two together; give it separate `database` and `owner` values.
- **A CloudNativePG cluster cannot be renamed (firm).** A new name is a new cluster: create it with an import from the
  old one (`bootstrap.initdb.import`), point the app at it, then delete the old one. Choose the name before the
  first deploy.

## Labels

The Kubernetes [recommended labels](https://kubernetes.io/docs/concepts/overview/working-with-objects/common-labels/),
on every object an app owns:

| Label                          | Value                                   | Example            |
|--------------------------------|-----------------------------------------|--------------------|
| `app.kubernetes.io/part-of`    | the app                                 | `shop`             |
| `app.kubernetes.io/component`  | `app`, `database`, `cache`, `worker`, … | `database`         |
| `app.kubernetes.io/name`       | what this workload is                   | `shop`, `postgres` |
| `app.kubernetes.io/instance`   | this installation of it                 | `shop-postgres`    |
| `app.kubernetes.io/managed-by` | the tool that applies it                | `Helm`             |

- **`part-of` is the filter.** `kubectl get pods -A -l app.kubernetes.io/part-of=shop`, and the same selector in k9s
  or Headlamp, shows the app's workloads and nothing else, each marked by `component`.
- **Operators make the pods; tell them to label them.** A CloudNativePG `Cluster` copies labels onto its pods,
  Services and volumes from `spec.inheritedMetadata`, not from its own metadata.
- **Keep version labels off stateful pods.** `helm.sh/chart` and `app.kubernetes.io/version` change with every chart
  release. On a Deployment that is a harmless rollout; copied through `inheritedMetadata` it touches every database
  instance on every chart bump. Put them on the `Cluster` object, not into what it hands down.

## Environments

**Default: one cluster per environment, and no environment in the names inside it.** The environment is in the
cluster's name, and from there in hostnames, DNS owner IDs and OIDC clients. The same manifests then deploy
unchanged to test and production, which is the point of having both.

Two kinds of cluster break the default, on purpose:

- **One cluster holding several environments** (a sandbox, a preview cluster): one namespace per environment,
  `<app>-<env>` (`shop-dev`, `shop-test`), with the objects inside keeping their plain names, so manifests stay
  identical and only the namespace differs. Hostnames carry the environment: `<app>-<env>` on the main cluster,
  `<app>-<env>-<cluster>` elsewhere. `part-of` stays `shop`; a label `environment=<env>` (not one of the
  recommended set) tells them apart.
- **A shared cluster serving several environments** (an `ops` cluster with Grafana for test and for production):
  one instance per environment is `<tool>-<env>` in its own namespace (`grafana-test`, `grafana-prod`); one
  instance watching all of them stays `grafana` and tells environments apart by a label on what it receives
  (`cluster`, `environment`).

The rule under both: **the environment appears once per object**, in the cluster or in the namespace, never again in
the object's own name. `shop-test/shop-test-postgres` says it twice.

## Pitfalls

- **Argo CD and Helm both use `app.kubernetes.io/instance`.** Argo CD's label tracking marks what it owns with that
  label, which Helm charts already set to the release name; an Application named differently from a release then
  claims, or prunes, the wrong objects. Argo CD 3.0 made annotation tracking the default, but upgraded installs and
  copied values can still carry `label`. Write `application.resourceTrackingMethod: annotation` (in `argocd-cm`)
  out, especially on a cluster where Flux also installs Helm releases.
- **A hand-made Secret Argo CD should read needs its label.** A repository credential is found only with
  `argocd.argoproj.io/secret-type=repository`; a Secret referenced from `argocd-cm` (`$<secret>:<key>`) only with
  `app.kubernetes.io/part-of=argocd`. Neither is an error when missing: the repository is unknown, the value empty.
- **The admin context is not always `admin@<cluster>`.** `talosctl kubeconfig` writes `admin@<cluster>`, but tools
  that wrap it can choose their own (topf writes `topf@<cluster>`). Rename it when the file is written, or name the
  tool's form in your convention; a merged kubeconfig showing two spellings looks like two clusters.
- **Renaming an OIDC client is not free.** Its ID is in the API server's audiences, in kubeconfigs, in token caches
  and in the identity provider's consent records. Keep the old client beside the new one until every consumer has
  moved.

## Not covered

- Cloud resource names (resource groups, VNets, managed clusters). Those follow the cloud's own convention, e.g.
  Azure's `<type>-<workload>-<env>-<region>`, outside the cluster.
- VM IDs. Deriving them from addresses leaves gaps and ties renumbering to re-creating VMs; use the hypervisor's own
  numbering and record the mapping in the inventory.

## References

- Kubernetes: [Recommended labels](https://kubernetes.io/docs/concepts/overview/working-with-objects/common-labels/),
  [Object names and IDs](https://kubernetes.io/docs/concepts/overview/working-with-objects/names/)
- Argo CD: [Resource tracking](https://argo-cd.readthedocs.io/en/stable/user-guide/resource_tracking/)
- CloudNativePG: [Bootstrap and import](https://cloudnative-pg.io/documentation/current/database_import/),
  `spec.inheritedMetadata` in the [API reference](https://cloudnative-pg.io/documentation/current/cloudnative-pg.v1/)
- external-dns: [TXT registry and owner ID](https://kubernetes-sigs.github.io/external-dns/latest/docs/registry/txt/)
