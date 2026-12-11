# S3 accounts with single sign-on

| Kind          | Building block                                                                                                |
|---------------|---------------------------------------------------------------------------------------------------------------|
| Builds on     | [s3-over-plain-files](../s3-over-plain-files/README.md), an OpenID Connect provider, a reverse proxy with TLS |
| Verified with | Versity Gateway 1.12.0, Authelia 4.39.28, Traefik 3, AWS CLI 1.46, Ubuntu 24.04 LXCs, December 2026           |

One set of S3 accounts for every Versity gateway in the lab, kept in a standalone Versity IAM service, and people
signing in to the S3 WebUI with the lab's identity provider instead of pasting an access key. Apps keep static
keys; people get temporary ones.

Authelia is the identity provider in the examples; any OpenID Connect provider works, since the IAM service reads
only `aud` and `sub` from the ID Token.

## How it fits together

```text
person ──OIDC, PKCE──> identity provider ──ID Token──> IAM service (STS) ──temporary keys──> browser ──SigV4──> gateway
app ──────────────────────── static access key, issued by the IAM service ───────────────────────────────────> gateway
                                        gateways check every signature with the IAM service, over mutual TLS
```

```text
edge host (192.168.1.5): reverse proxy, identity provider, and versitygw@iam
  https://s3.lab.example.com       WebUI           -> 127.0.0.1:7078
  https://s3-iam.lab.example.com   IAM and STS API -> 127.0.0.1:7076
  192.168.1.5:7077                 private API for gateways, mutual TLS, not through the proxy
nas (192.168.1.20): versitygw@nas, https://nas-s3.lab.example.com
```

Four choices shape it:

- **The IAM service sits beside the identity provider and the reverse proxy.** That host is already up first,
  everything already depends on it for names and TLS, and the sign-in flow crosses all three. The cost is that it
  now holds every S3 secret beside the identity provider's.
- **A dedicated CA for the gateway link**, not the lab-wide one. The IAM service accepts any client certificate
  its CA signed, so a shared CA would let any host with a lab certificate act as a gateway and check signatures.
- **The WebUI has a host name of its own.** Under a path on a gateway's host, path-style S3 would read the path as
  a bucket name.
- **A role per kind of person, pinned to the client and the subject.** The trust policy accepts a token only for
  the WebUI's client ID and only for named subjects.

## Which IAM

A Versity gateway uses one IAM backend at a time:

| Backend                     | Accounts                                  | Temporary keys, sign-in | Fits                                      |
|-----------------------------|-------------------------------------------|-------------------------|-------------------------------------------|
| Internal file (`--iam-dir`) | A JSON file on the gateway, plaintext     | No                      | One gateway, apps only                    |
| Vault / OpenBao             | KV v2, read by the gateway with AppRole   | No                      | Secrets in a vault, one mount per gateway |
| **Standalone IAM service**  | Its own store (a directory, or Vault)     | **Yes** (STS)           | Several gateways, people signing in       |
| LDAP, FreeIPA, S3           | Directory attributes, IPA, another bucket | No                      | An existing directory                     |

Only the standalone service implements STS (`AssumeRole`, `AssumeRoleWithWebIdentity`), so only it can turn an
identity-provider sign-in into S3 keys. It is the same `versitygw` binary, run as `versitygw iam`.

Its account model is AWS's: users with access keys, roles with trust and permission policies, and ARNs under the
fixed account ID `000000000000`. Bucket policies on the gateways name users by ARN
(`arn:aws:iam::000000000000:user/<name>`), not by access key as with the internal file.

## Build

### 1. The CA and the certificates

```shell
./make-ca.sh ca
./make-ca.sh server edge.lab.example.com 192.168.1.5
./make-ca.sh gateway nas
```

[`make-ca.sh`](make-ca.sh) writes EC P-256 keys and certificates into `./pki`: the CA for ten years, the others
for three. Put their contents into the vault files of the IAM playbook (`vgw_pki_ca_crt`,
`vgw_pki_iam_server_crt`, `vgw_pki_iam_server_key`) and the gateway's (`vgw_pki_ca_crt`, `vgw_pki_gateway_crt`,
`vgw_pki_gateway_key`), keep the CA key in a vault for the next gateway, and delete `./pki`.

### 2. The IAM service

Create `vault.yml` with the root account the gateways use (`vgw_root_access`, `vgw_root_secret`) and the
certificates, then:

```shell
ansible-playbook -i inventory versitygw-iam.yml --check --diff
```

```shell
ansible-playbook -i inventory versitygw-iam.yml
```

[`versitygw-iam.yml`](versitygw-iam.yml) installs the package, runs `versitygw@iam` as a non-root user under
`ProtectSystem=strict` with its state in `/var/lib/versitygw-iam`, and configures the WebUI for the identity
provider. The start-up banner lists the IAM API, the private listener and the WebUI; about 20 MB of memory.

The identity provider resolves to a LAN address, which the IAM service refuses by default as an OIDC endpoint
(a guard against requests to internal services). `VGW_IAM_OIDC_ALLOW_PRIVATE_ENDPOINTS=true` allows it; TLS is
still verified against the system's trust store.

### 3. The reverse proxy

[`traefik-s3-iam.yaml`](traefik-s3-iam.yaml) publishes the WebUI and the API. Neither gets an auth middleware.
The private port stays off the proxy.

### 4. The identity provider

Add the client and the CORS block from [`authelia-oidc.yaml`](authelia-oidc.yaml) and validate before restarting.
The client is public with PKCE, because the flow runs in the browser; its redirect URI is the WebUI's root. The
browser calls the token endpoint from the WebUI's origin, which needs CORS; Authelia has none by default.
Discovery is open to every origin already.

Find the subject of each person who should sign in. Authelia's `sub` is an opaque UUID per user, not the username,
created the first time the user signs in to any client; it is in the `user_opaque_identifier` table of its
storage (service `openid`), or in any ID Token the user gets.

### 5. What goes into the IAM

With the AWS CLI, signed with the root account, against `https://s3-iam.lab.example.com`:

```shell
export AWS_DEFAULT_REGION=us-east-1 AWS_ENDPOINT_URL=https://s3-iam.lab.example.com
aws iam create-open-id-connect-provider --url https://auth.lab.example.com --client-id-list versity-webui
aws iam create-role --role-name s3-admins --assume-role-policy-document file://policies/s3-admins.trust.json
aws iam put-role-policy --role-name s3-admins --policy-name admin --policy-document file://policies/s3-admins.permissions.json
```

The provider's certificate thumbprint is fetched automatically. [`policies/s3-admins.trust.json`](policies/s3-admins.trust.json)
accepts a token whose audience is `versity-webui` and whose subject is one of the listed ones; put the real
subjects in. [`policies/s3-admins.permissions.json`](policies/s3-admins.permissions.json) grants everything: S3 on
every paired gateway, and IAM. The WebUI's role is set in the IAM playbook (`vgw_oidc_role_arn`).

An app gets a user and a key:

```shell
aws iam create-user --user-name backup-job
aws iam create-access-key --user-name backup-job > key.json   # into the secret store, then delete
```

and its buckets in a gateway's bucket register, by ARN.

### 6. Pair the gateways

In [s3-over-plain-files](../s3-over-plain-files/README.md), set `vgw_iam: standalone`, the endpoint
`edge.lab.example.com:7077`, the gateway's certificate, and `vgw_cors_origin: https://s3.lab.example.com` (the
WebUI calls each gateway from its origin). Use the same root account. At start the gateway logs the IAM service's
version and protocol; then sign in at the WebUI.

Add each gateway's S3 URL to `vgw_gateway_urls` in the IAM playbook, so the WebUI offers it.

## Checking it

| Check                                                 | Expected                                     |
|-------------------------------------------------------|----------------------------------------------|
| An app key reads its bucket                           | Objects listed                               |
| The same key writes to a read-only bucket             | `AccessDenied`                               |
| `aws sts get-caller-identity` with the app key        | `arn:aws:iam::000000000000:user/backup-job`  |
| A forged token to `AssumeRoleWithWebIdentity`         | `AccessDenied`                               |
| A key from a previous internal IAM file               | `InvalidAccessKeyId`                         |
| `OPTIONS` on the token endpoint from the WebUI origin | That origin in `Access-Control-Allow-Origin` |
| "Sign in with Authelia" in the WebUI                  | Signed in with the role's rights             |

All seven measured as expected.

## Migrating from the internal file

Every key changes: the IAM service issues its own (`AKIA…`), and keys cannot be imported with a chosen value.
Bucket policies change from access keys to ARNs, and a policy naming a user the IAM does not know is refused, so
create the users first. Bucket owners stay the root account. Do it before there are many consumers.

## Pitfalls

- **`/etc/versitygw.d` is `0700 root`** from the package, because the configuration holds the root key. The
  service user cannot read certificates there; put them in a directory of their own.
- **`:7077` listens on every interface**, VPN tunnels and container bridges included. Give the private port an
  address.
- **The private port refuses connections without a client certificate** (`certificate required`): that is the check
  working, not a fault.
- **A LAN identity provider needs `AllowPrivateEndpoints`**, or creating the OIDC provider and signing in fail.
- **The subject is not the username.** A trust condition on the username matches nobody.
- **Changing a gateway's IAM backend invalidates every key** it accepted before.

## Not tested

- **The IAM service down.** Gateways cache signing keys for a short while; new keys, and gateways restarting,
  should fail until it is back. How long cached keys keep working was not measured.
- **A second gateway** on the same IAM service; the design and the code support it.
- **A role chosen by group** (`--webui-oidc-role-claim`), for people who should not be admins. Authelia would need
  a claims policy to put the claim in the ID Token.
- **Whether the fetched thumbprint is pinned**, i.e. whether a change of the identity provider's certificate chain
  breaks sign-in until the provider's thumbprint is updated.
- **How long a deleted key keeps working** at the gateways.
- **Vault or OpenBao as the IAM's store.**

## References

- [Versity Gateway](https://github.com/versity/versitygw): the `iam` command, `--iam-standalone-*` and
  `--webui-oidc-*` options in `versitygw --help`, and the packaged `/etc/versitygw.d/example-iam.conf`
- [AWS: OIDC federation and role trust policies](https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_providers_oidc.html)
- [AWS STS: AssumeRoleWithWebIdentity](https://docs.aws.amazon.com/STS/latest/APIReference/API_AssumeRoleWithWebIdentity.html)
- [Authelia: OpenID Connect clients](https://www.authelia.com/configuration/identity-providers/openid-connect/clients/)
  and [provider CORS](https://www.authelia.com/configuration/identity-providers/openid-connect/provider/#cors)
