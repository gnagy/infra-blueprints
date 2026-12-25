# Signing in to Kubernetes with OIDC

| Kind          | Building block                                                                                                               |
|---------------|------------------------------------------------------------------------------------------------------------------------------|
| Builds on     | [kubernetes-single-node](../kubernetes-single-node/README.md), or any Talos cluster configured with topf                     |
| Verified with | Talos 1.14.7, Kubernetes 1.37.2, Authelia 4.39.28, kubelogin 1.36.4, kubectl 1.37.2, December 2026                           |
| Related       | [cilium-on-talos](../cilium-on-talos/README.md) (an API server restart can switch its Gateway API controller off)            |
| Naming        | [kubernetes-naming-and-labels](../kubernetes-naming-and-labels/README.md): the cluster's name in other systems, apps, labels |

People sign in to the cluster with the lab's identity provider instead of sharing the admin kubeconfig.
`kubectl` gets a token from the identity provider through the kubelogin plugin, the API server checks it, and
every request runs as that person, with the rights their groups give them. The admin certificate stays, for
break-glass and for the cluster's own tooling.

Authelia is the identity provider in the examples; any OpenID Connect provider that can put the username and the
groups in the ID Token works the same way.

## How it fits together

```text
kubectl ── exec ──> kubelogin ── browser, PKCE ──> identity provider (client k8s-k1-kubectl)
   │                    └── caches the ID Token in ~/.kube/cache/oidc-login
   └── ID Token as bearer ──> API server: issuer and audience k8s-k1-kubectl trusted (04-oidc.yaml)
                                user lab-authelia:alice, groups lab-authelia:admins ──> RBAC (people.yaml)
```

Three choices shape it:

- **One client per cluster and app, named `k8s-<cluster>-<app>`.** An ID Token's audience is the ID of the client
  it was issued to, and the API server accepts a token whose audience it lists. If every cluster accepted one
  shared client, a token for one cluster would work on all of them, including any cluster or tool you only test.
  With one client per cluster, it works only where it was meant to. The cost is one login per cluster, and with
  the identity provider's session still open that is a redirect, not a password.
- **A prefix on users and groups naming the issuer**, here `lab-authelia:`. Kubernetes' own users and groups start
  with `system:`, and a group called `system:masters` in the identity provider would otherwise be cluster-admin with
  no RBAC at all. Naming the issuer, not the protocol, keeps a second issuer from sharing the prefix.
- **Rights by group, not by person.** `admins` and `viewers` are enough for a lab; a group nobody is in grants
  nothing, so binding both costs nothing.

## Naming

One name per thing, each saying what it identifies, so names from several clusters and issuers never meet:

| Thing                         | Name                  | Example                                           |
|-------------------------------|-----------------------|---------------------------------------------------|
| The issuer                    | `<realm>-<provider>`  | `lab-authelia`: the lab's users, kept in Authelia |
| Users and groups in RBAC      | `<issuer>:<name>`     | `lab-authelia:alice`, `lab-authelia:admins`       |
| Group bindings                | `<issuer>-<group>`    | ClusterRoleBinding `lab-authelia-admins`          |
| Clients at the provider       | `k8s-<cluster>-<app>` | `k8s-k1-kubectl`, `k8s-k1-headlamp`               |
| Kubeconfig cluster entry      | `<cluster>`           | `k1`                                              |
| Kubeconfig user and context   | `<issuer>@<cluster>`  | `lab-authelia@k1`                                 |
| The admin certificate context | `admin@<cluster>`     | `admin@k1`, as `talosctl kubeconfig` writes it    |

- **The issuer's name is the realm, then the provider.** The realm is whose users these are (the lab, a team); the
  provider is the software that vouches for them. A provider can be swapped while the realm stays, and then the
  prefix changes on purpose: the trust source did change. Kubernetes' own old default was the issuer URL.
- **A kubeconfig user entry names a way to sign in, not a person.** Whoever signs in at the provider is who the
  token says; `kubectl auth whoami` shows it. The entry still needs a name unique across clusters: merged
  kubeconfigs keep the first entry of each name, and a user entry called plain `oidc` in every file would send every
  cluster the first cluster's client ID.
- **One kubeconfig file per cluster**, and the admin certificate's file kept out of any merged list, so the admin
  context is never a default by accident.

## Build

### 1. The client in the identity provider

[`authelia-clients.yaml`](authelia-clients.yaml) is the part of Authelia's `configuration.yml` to add: a public
client (kubelogin runs on a workstation and cannot keep a secret), PKCE with S256, redirects to the loopback
ports kubelogin listens on, and a claims policy. Validate Authelia's configuration before restarting it.

The claims policy matters: Authelia keeps the ID Token small and puts `preferred_username` and `groups` in the
userinfo response, which the API server never reads. Without it, the API server sees a user with no name and
refuses every token.

Put people in the groups `admins` and `viewers` in the identity provider.

### 2. Trust the identity provider

Copy [`topf/control-plane/04-oidc.yaml`](topf/control-plane/04-oidc.yaml) beside the cluster's other control-plane
patches, set the issuer and the cluster's client, then:

```shell
topf apply --dry-run
```

```shell
topf apply --mode no-reboot
```

Talos restarts the API server; it is back in about a minute. Client certificates and ServiceAccount tokens keep
working beside OIDC. On Cilium, check afterwards that the operator still runs its Gateway API controller
(cilium-on-talos, "The operator can switch Gateway API off for good").

### 3. Bind the groups

```shell
kubectl --kubeconfig kubeconfig apply -f people.yaml
```

[`people.yaml`](people.yaml) makes `lab-authelia:admins` cluster-admin and `lab-authelia:viewers` `view`. The built-in `view` role
does not cover custom resources unless something adds them, so `gitops-view` adds Flux's and Argo CD's objects to
it through the aggregation label; viewers still cannot read Secrets. On a cluster run by GitOps, put the file
in the repository with the platform instead.

Check the rules without signing in, as the admin:

```shell
kubectl --kubeconfig kubeconfig auth can-i list helmreleases.helm.toolkit.fluxcd.io -A --as=x --as-group=lab-authelia:viewers
kubectl --kubeconfig kubeconfig auth can-i get secrets -A --as=x --as-group=lab-authelia:viewers
```

Measured: yes, then no.

### 4. The kubeconfig

Install [kubelogin](https://github.com/int128/kubelogin), the `kubelogin` binary on the `PATH`, then:

```shell
CLUSTER=k1 ISSUER=https://auth.lab.example.com ISSUER_NAME=lab-authelia ./kubeconfig-oidc.sh kubeconfig > kubeconfig.oidc
```

[`kubeconfig-oidc.sh`](kubeconfig-oidc.sh) copies the API server's address and CA certificate from the admin
kubeconfig and adds a user that runs `kubelogin get-token`. The result holds no secret and can be committed and
handed out.

```shell
kubectl --kubeconfig kubeconfig.oidc auth whoami
```

The first call opens the login in the browser; `whoami` then shows `lab-authelia:<user>` and the groups. Later calls use
the cached ID Token. When it expires (an hour in Authelia), kubelogin opens the browser again, and while the
identity provider's session lasts that is a redirect, with no password and no consent screen.

## People, machines and refresh tokens

The clients here are interactive: a person at a browser or at `kubectl`. They get no refresh token, so no
`offline_access` scope and no `refresh_token` grant, and the client is set not to ask for consent. When the ID
Token expires, the client sends the browser back to the identity provider, whose own session (in Authelia: an
hour, 15 minutes idle, a month with "remember me") signs the person in again without a question.

The reason is consent. Following OpenID Connect Core, Authelia asks for consent every time it issues a refresh
token, whatever the client's `consent_mode` says, so a client that asks for `offline_access` gets a consent
screen on every login. A refresh token also outlives the person's session at the identity provider, which an
interactive client does not need.

Machines do not use a person's tokens at all. Inside the cluster they get a ServiceAccount; outside it, a
ServiceAccount token from `kubectl create token`, or a client of their own at the identity provider with the
`client_credentials` grant (see "The admin certificate" below).

Some tools ask for `offline_access` on their own: the `argocd` CLI adds it whenever the provider lists it in its
discovery document, and a scope the client is not registered for fails the login. Such a client keeps
`offline_access` and the consent screen that comes with it.

## Web UIs

A web UI that acts as the signed-in user, such as Headlamp, is a second client of its own: confidential, with a
secret and the UI's redirect URL, and its ID added to the cluster's audiences (`k8s-k1-headlamp`). The UI passes
the user's token to the API server, so its own ServiceAccount needs no rights. Tested with Headlamp; not written
up here.

## The admin certificate

`talosctl kubeconfig` writes a client certificate for `CN=admin, O=system:masters`, valid for a year; topf's is
valid for 12 hours. The group `system:masters` skips RBAC altogether, and a certificate cannot be revoked short of
replacing the cluster's CA. So:

- Keep it for break-glass: the identity provider is down, or RBAC is broken.
- Prefer a short one: `topf kubeconfig` when you need it, rather than a year-long file on disk.
- Keep it out of version control, like the Talos secrets bundle it is made from.

Automation is not a person: a controller, a CI job or a script gets a ServiceAccount with the rights it needs.
Inside the cluster it uses the token Kubernetes mounts; outside, a short-lived one from
`kubectl create token <sa> --duration=1h`, not a long-lived token Secret.

## Pitfalls

- **The Talos patch replaces the anonymous-access default.** `KubeAuthenticationConfig` carries the whole
  `AuthenticationConfiguration`, and without the `anonymous` block in this patch the health checks Talos and load
  balancers make without credentials get 401.
- **Group names in RBAC carry the prefix.** A binding to `admins` matches nobody; it has to be `lab-authelia:admins`.
- **kubelogin has no `--oidc-use-pkce`.** PKCE is `--oidc-pkce-method=S256`, and the identity provider must require it
  for the client too.
- **Renaming a client logs everyone out of it**: kubelogin caches tokens per issuer and client ID, and the old
  audience disappears from the API server. Pick the names before handing out kubeconfigs.
- **Every change to the patch restarts the API server**, with what a restart brings (a minute without the API; on
  Cilium, the Gateway API pitfall above).

## Not tested

- The identity provider down: by design, tokens already issued keep working until they expire (an hour by
  default in Authelia) and new logins fail; the admin certificate still works.
- Several issuers on one cluster; `AuthenticationConfiguration` allows them.

## References

- [Kubernetes: authenticating with structured configuration](https://kubernetes.io/docs/reference/access-authn-authz/authentication/#using-authentication-configuration)
- [Kubernetes: using RBAC authorization, aggregated ClusterRoles](https://kubernetes.io/docs/reference/access-authn-authz/rbac/#aggregated-clusterroles)
- [Talos configuration reference, KubeAuthenticationConfig](https://docs.siderolabs.com/talos/latest/reference/configuration/)
- [kubelogin](https://github.com/int128/kubelogin)
- [Authelia OpenID Connect clients](https://www.authelia.com/configuration/identity-providers/openid-connect/clients/)
  and [claims policies](https://www.authelia.com/configuration/identity-providers/openid-connect/provider/#claims_policies)
