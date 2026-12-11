# S3 over plain files

| Kind          | Building block                                                                                                      |
|---------------|---------------------------------------------------------------------------------------------------------------------|
| Builds on     | A NAS host or container that already serves a directory tree (SMB, NFS), and a reverse proxy with TLS               |
| Verified with | Versity Gateway 1.12.0, Ubuntu 24.04 in a privileged Proxmox LXC, ZFS, Traefik 3, December 2026                     |
| Related       | [s3-sso-with-oidc](../s3-sso-with-oidc/README.md) (accounts in one IAM service, sign-in with the identity provider) |

An S3 endpoint over directories that already exist on a NAS, so SMB clients and S3 clients see the same files.
Only the directories you choose become buckets, each read-only or read-write, and a bucket can be readable
without signing for a web app or a media player.

**Only the read paths are verified**: listing, `GET`, ranged `GET`, `HEAD`, anonymous reads, and writes being
refused. Writing new objects, read-write shares and multipart uploads are described but were not run; see
[Not tested](#not-tested).

## Why a gateway and not an object store

Object stores keep data in a format of their own: chunks, volumes, erasure-coded parts. Garage, SeaweedFS and
RustFS do; MinIO has since 2022, and its community edition has been archived since April 2026. None of them can
serve a directory that already exists: they can only ingest a copy of it.

A **gateway** translates S3 calls into file operations on a filesystem. An object written over S3 is a file, and a
file dropped in over SMB is an object. [Versity Gateway](https://github.com/versity/versitygw) is one: Apache-2.0,
one Go binary, with versioning, object lock, bucket policies, a WebUI and a separate IAM service with STS. Its
`posix` backend is what this blueprint uses. `rclone serve s3` and s3proxy also serve plain files, but are marked
experimental or meant for testing.

Versity has **no lifecycle rules** on the posix backend, so expiry is a job, not a bucket setting.

## How it fits together

```text
S3 client ──https──> reverse proxy (nas-s3.lab.example.com) ──http──> versitygw on the NAS, :7070
                                                                        │ user versitygw, ProtectSystem=strict
                                                                        ▼
                     /srv/s3/                  gateway root: one entry per bucket
                       movies -> /mnt/data/media/movies      an existing share, read-only
                       backups/                              a new bucket, read-write
                     /var/lib/versitygw/sidecar/  every bucket's and object's metadata
SMB client ──────────> /mnt/data/...           the same files
```

The examples use a NAS container `nas` at `192.168.1.20` with its data at `/mnt/data`, and a reverse proxy at
`192.168.1.5` holding a `*.lab.example.com` certificate.

Five choices shape it:

- **Buckets are opt-in.** The gateway's root is a dedicated directory, not the data tree. Every top-level entry
  in it is a bucket, so nothing appears in S3 unless it was put there. An existing share is a **symlink** to its
  directory (`--bucketlinks`); a new bucket is a plain directory. Bucket names must be lowercase and DNS-safe,
  which existing share names often are not; the symlink's name is the bucket's.
- **Metadata goes in a sidecar directory** (`--sidecar`). By default Versity keeps a bucket's owner ACL and policy,
  and each object's content type, tags and checksums, as extended attributes on the directory and the files. A
  read-only share cannot take them, and on a read-write share they would scatter `user.*` attributes over files
  people own. With a sidecar, reading and adopting a bucket write nothing to the share.
- **Read-only is enforced twice.** The **bucket policy** decides what each caller may do, and answers a write with
  `AccessDenied`. **The gateway's own access** is the safety net for a policy mistake or a gateway bug: it runs as
  a dedicated non-root user under `ProtectSystem=strict`, so the whole data tree is read-only to it except the
  paths listed in `vgw_rw_paths`. A symlink has no permissions of its own; the target's and the unit's sandbox
  decide.
- **The gateway is not root.** In a privileged container root is root on the host, and root skips file
  permissions. Files the gateway writes are owned by its user; per-account ownership (`--chuid`, `--chgid`) would
  need `CAP_CHOWN` and leave files the gateway can no longer change, so it is not used. Group membership and the
  share's modes decide what SMB users can do with them.
- **One TLS name per gateway, at the reverse proxy**, with no auth middleware: S3 clients sign their own
  requests and cannot follow a login redirect.

## Build

### 1. The bucket register

The playbook's `vgw_buckets` is the list of what is exposed and to whom. Keep it in version control: a bucket that
exists without an entry is indistinguishable from data nobody chose to share.

```yaml
vgw_buckets:
  - name: movies                     # bucket name: lowercase, DNS-safe
    target: /mnt/data/media/movies   # an existing directory: a symlink bucket
    readers: []                      # access keys (internal IAM) or user ARNs (standalone IAM)
    anonymous_read: true             # unsigned GET and list
  - name: backups                    # no target: a new directory under the root
    readers: [backup-job]
vgw_rw_paths: []                     # add a symlink target here to make it writable to the gateway
```

### 2. The secrets

Create `vault.yml` beside the playbook with `ansible-vault create vault.yml`: the root account
(`vgw_root_access`, `vgw_root_secret`, 40 random characters) and, for the internal IAM, the app accounts:

```yaml
vgw_users:
  - { access: backup-job, secret: "<40 random characters>", role: user }
```

The root account is for administration only. Every consumer gets an account of its own with the `user` role, and
bucket policies grant it its buckets.

### 3. Install and configure

[`versitygw-gateway.yml`](versitygw-gateway.yml) installs the upstream `.deb` (checksum pinned), creates the user,
the root, the symlinks and the sidecar, writes `/etc/versitygw.d/nas.conf` and a systemd drop-in for the package's
`versitygw@.service`, then adopts the buckets and applies their policies:

```shell
ansible-playbook -i inventory versitygw-gateway.yml --check --diff
```

```shell
ansible-playbook -i inventory versitygw-gateway.yml
```

In check mode the install and start fail, because nothing was downloaded; the rest shows what would change.
The policy step re-sends every policy on each run.

### 4. Adopting a bucket

A directory the gateway did not create has **no owner**, and every request to it fails until it has one. The
playbook makes the root account its owner (`versitygw admin change-bucket-owner`) and then applies the policy, in
that order, because **changing the owner deletes the bucket's policy**. A new bucket appears as soon as its symlink
or directory exists; there is nothing to reload.

### 5. The bucket policy

[`templates/bucket-policy.json.j2`](templates/bucket-policy.json.j2) writes up to two statements: `readers` get
`s3:GetObject` and `s3:ListBucket`, and `anonymous_read` gives the same to `"*"`. They are separate statements
because **`"*"` must stand alone in a `Principal`**; Versity refuses a policy that mixes it with named principals.
It also refuses a policy that names a principal its IAM does not know.

### 6. The reverse proxy

[`traefik-nas-s3.yaml`](traefik-nas-s3.yaml) routes `nas-s3.lab.example.com` to the gateway. The gateway is told to
take client addresses from `X-Forwarded-For`, but only from the proxy (`VGW_TRUSTED_PROXIES`), which is what
`aws:SourceIp` conditions in a policy see.

## Using it

Path-style addressing, any region string the gateway is configured for (`us-east-1` here):

```shell
curl "https://nas-s3.lab.example.com/movies?list-type=2&delimiter=%2F"
```

```shell
curl --aws-sigv4 "aws:amz:us-east-1:s3" --user "$ACCESS:$SECRET" -r 0-1048575 -o part \
  "https://nas-s3.lab.example.com/movies/some%20film/film.mp4"
```

AWS CLI, `~/.aws/config`:

```ini
[profile nas]
region = us-east-1
endpoint_url = https://nas-s3.lab.example.com
s3 =
  addressing_style = path
```

Measured through Traefik on one host: an anonymous ranged `GET` of 10 MiB at about 36 MB/s, served from a single
HDD. A single measurement, not a benchmark.

### Web apps

A browser cannot sign a request, so an `<img>` or `<video>` tag pointing at a bucket needs one of:

| Pattern        | How                                                                        | Built here |
|----------------|----------------------------------------------------------------------------|------------|
| Anonymous read | `anonymous_read: true`, optionally narrowed with `aws:SourceIp`            | Yes        |
| App proxy      | The app checks its user and streams the object with its own key            | No         |
| Presigned URL  | The app signs a short-lived URL per object with its own key                | No         |
| Edge auth      | Reverse-proxy `forwardAuth` to the identity provider, then a signing proxy | No         |

In every pattern the gateway authenticates the **app** and the app authenticates its **user**; the gateway never
learns who the person is. A presigned URL must be signed for the host name the browser uses.

## Pitfalls

- **Files written outside S3 have no ETag** on `HEAD`, and are served as **`text/plain`**: there is no stored
  content type. Sync tools that compare ETags see them as changed; a browser given a `.mp4` link may not play it
  inline.
- **A write the filesystem refuses comes back as 500 `InternalError`**, not 403. The root account passes every
  policy, so writing to a read-only share as root shows this; nothing is written.
- **SMB debris shows up as objects**: macOS `._*` AppleDouble files and `.DS_Store`. A listing of a share used from
  Macs starts with them.
- **Non-owners see no buckets.** `ListBuckets` returns only buckets an account owns
  (`VGW_LIST_BUCKETS_SCOPE=owned`). A reader reaches its bucket by name.
- **`/etc/versitygw.d` is `0700 root`** from the package: it holds the root key. Files the service user must read,
  such as certificates, go elsewhere.
- **A WebUI under a path on the S3 host takes that path as a bucket name.** Path-style `/ui/...` is bucket `ui`.
  Give the WebUI a host name of its own.
- **A sidecar entry outlives a file renamed or deleted over SMB.** Harmless, but it accumulates.
- **The gateway root needs space only for symlinks.** A new bucket under it lives on whatever disk the root is on;
  put the root, or the new bucket, on the data pool.

## Not tested

- **Any write**: a new bucket, a read-write share, multipart uploads (large ones through a reverse proxy with a
  read timeout, Traefik's default being 60 s), overwrite, delete, versioning, object lock.
- **SMB and S3 writing the same files**: ownership, group and modes, especially without POSIX ACLs (ZFS
  `acltype=off`).
- This generic playbook as written; it is derived from the one that ran, with the internal-IAM and new-bucket
  branches unexercised.

## References

- [Versity Gateway](https://github.com/versity/versitygw) and its [wiki](https://github.com/versity/versitygw/wiki)
- [AWS: bucket policy elements, Principal](https://docs.aws.amazon.com/AmazonS3/latest/userguide/bucket-policies.html)
- [systemd.exec: ProtectSystem, ReadWritePaths](https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html)
