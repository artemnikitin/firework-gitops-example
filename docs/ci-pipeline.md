# CI Image Pipeline

The `build-images` workflow runs on every pull request, every push to `main`,
a weekly schedule, and on manual dispatch.
It builds the tenant rootfs images twice, once for `linux/arm64` and once for
`linux/amd64`.

On pushes to `main`, on the weekly schedule, and on manual dispatch (when run
against `main`), each matrix build job publishes its architecture to the
configured S3 bucket and, when configured, authenticates to GCP in the same job
and uploads that architecture to its GCS bucket. Both architectures share one
bucket per cloud: the generated `*-rootfs.ext4` filenames are identical across
architectures, so each is stored under an `<arch>/` key prefix.

## Change-aware builds

To avoid rebuilding every tenant image on every run, `scripts/build-images.sh`
skips a tenant service when its YAML file and overlay directories
(`configs/<service>/`, `configs/<tenant>-<service>/`) haven't changed since a
comparison commit (the PR's base commit, or the previous commit on `push`). A
change to any shared pipeline input (`scripts/docker-to-rootfs.sh`,
`scripts/build-images.sh`, `scripts/fc-init.sh`, `scripts/firework-prestart`,
`fc-init.ref`, `Makefile`, or the workflow file itself) forces a full rebuild
of every service, since those affect every image. A changed `fc_init` in a
service YAML rebuilds that service.

This cannot detect a mutable `source_image` tag being re-pushed upstream. The
weekly scheduled run therefore always does a full rebuild and upload. You can
also trigger a full
rebuild+upload immediately via `workflow_dispatch` (`force_rebuild` input,
defaults to `true`) — do this once after merging a change to this
change-detection logic, and any time the buckets need to be forced back in
sync with git history.

Local `make build` runs are unaffected: without `FORCE_REBUILD`/
`COMPARE_BASE_SHA` set, the script always builds every service, same as
before this feature existed.

## Bucket configuration

One bucket per cloud holds every architecture: `S3_IMAGES_BUCKET` and
`GCS_IMAGES_BUCKET`. There are no per-architecture bucket variables. Both matrix
legs upload to the same bucket, under a key prefix taken from the platform they
were built for:

```text
<images-bucket>/
  amd64/tenant-1-kibana-rootfs.ext4
  arm64/tenant-1-kibana-rootfs.ext4
```

The prefix uses the Go architecture vocabulary (`amd64`, `arm64`) that
`TARGET_PLATFORM` already carries — deliberately not the AWS `x86_64` spelling,
which the agent would never look under. `push-images.sh` rejects an
unrecognised `TARGET_PLATFORM` rather than publishing without a prefix.

The Firework agent resolves the prefix from the architecture of the node it runs
on, so a node can only ever fetch images built for itself. Host and guest
architecture must match; before this layout a mismatch surfaced only at microVM
start, as a guest kernel panic.

A missing image fails at sync with an error naming the key — but only on a node
that has no local copy. The agent falls back to a cached image whenever an
object is absent, logging at debug level, so a node that already holds the image
stays quiet. Verify bucket contents directly rather than waiting for nodes to
report a gap.

This also means a mixed-architecture fleet needs no extra configuration: node
configs carry no architecture, so one desired state serves both.

`push-images.sh` takes an explicit `s3` or `gcs` backend argument rather than
inferring one from whichever bucket is set, and `make push-s3` / `make push-gcs`
pass it along with `TARGET_PLATFORM`. Each workflow upload step now exports only
its own provider's bucket, so inference would happen to work — but a local run
or a future step that exports both must not be able to publish to the wrong
object store. Inference is therefore still accepted only when exactly one bucket
variable is set, and errors when both are.
`scripts/test-push-images.sh` covers this and runs in CI.

### Objects from the previous layout

Before this layout, objects sat at the bucket root and both the agent and node
bootstrap read them there. Nothing reads the bucket root now, so any root-level
`*-rootfs.ext4` left over from that layout is inert and can be deleted whenever
convenient:

```bash
aws s3api list-objects-v2 --bucket "$BUCKET" --delimiter / \
  --query 'Contents[].Key' --output text | tr '\t' '\n'
```

`list-objects-v2` with `--delimiter /` returns only root-level keys, without the
`PRE <prefix>/` rows that a plain `aws s3 ls` emits — those rows have no object
name in the column a naive parse would read, which silently produces empty
entries.

Fresh nodes have no local image cache, so they depend on the prefixes being
populated before they boot. Run a `force_rebuild` dispatch after any change to
this pipeline and confirm both prefixes are present before deploying.

## CI config validation

Before building images, the `validate-config` CI job runs Firework's
`cmd/configcheck --require-remote-routing` against this repository's root. The
workflow pins the configuration contract to Firework
[`8060a7e`](https://github.com/artemnikitin/firework/tree/8060a7e9cb7fd04c3a1bb884e35c30a2c1b5d22f),
including duplicate host-port validation and service-name/volume-path bounds.
This is an explicit source revision, not automatic discovery of the live
control-plane or agent version. Keep the pin aligned with the deployed
runtime's configuration contract when rolling out core changes; update and
validate it deliberately rather than following a floating branch.

Host ports may repeat across services when the scheduler can place them on
separate nodes. A repeated host port within one service is invalid and fails
validation before image builds.

Before the image builds, the same job runs
`scripts/build-images.sh --check-fc-init`, described below.

## fc-init

Every image carries `/sbin/fc-init` from a build that Firework CI published to
`ghcr.io/artemnikitin/firework-fc-init` (see Firework's
[`docs/fc-init-builds.md`](https://github.com/artemnikitin/firework/blob/main/docs/fc-init-builds.md)).
`scripts/fc-init.sh` resolves the selection to one full commit, downloads it
with `oras`, verifies `SHA256SUMS`, and caches it under `.cache/fc-init/`. The
build log names the commit for every service, and `docker-to-rootfs.sh` still
checks the binary's ELF architecture.

A selection is one of:

| Form | Meaning | Moves |
| --- | --- | --- |
| `main` | newest build from Firework `main` | yes |
| `main@<sha>` | that commit, which must be on `main` | no |
| `pr-<N>` | newest build from Firework PR N's head | yes |
| `pr-<N>@<sha>` | that commit, which must be a build from PR N | no |
| `vX.Y.Z` | the build of that Firework release's tagged commit | no |

`<sha>` is the 7-character short form or the full 40 characters. A short SHA
is matched only against published builds, and fails when it matches none or
more than one. `vX.Y.Z` fails with "release ... is not published" until
Firework publishes that release.

Where it is set, in order of precedence:

1. `FC_INIT_REF`, for manual and test builds. CI ignores it.
2. `fc_init` in a service YAML, a build-only field like `source_image`:

   ```yaml
   source_image: "docker.elastic.co/kibana/kibana:8.19.11"
   rootfs_size_mb: 2048
   fc_init: "pr-123@1a2b3c4"  # build-only; omit for the default
   ```

3. `fc-init.ref` at the repository root: one value, `#` comments allowed.
4. `main`, when none of these is set.

Values in `fc_init` and `fc-init.ref` must be fixed forms (`main@<sha>`,
`pr-<N>@<sha>` or `vX.Y.Z`); `--check-fc-init` fails the run on a moving one.
It also warns, without failing, when a committed value is a build of a
Firework PR that closed without merging, or that merged while a newer `main`
build exists.

A new Firework `main` commit does not trigger a rebuild here. Services on the
default pick it up the next time they rebuild (their own change, a forced
rebuild or the weekly full rebuild), so services can carry different `main`
commits. Commit `fc-init.ref` to hold every service on one build.

Placement does not consider which `fc-init` an image carries. For a guest
protocol change, select the newer init only once every agent supports it.

Local builds can also set `FC_INIT_BIN` to a binary for the target platform,
which replaces selection for every service. Registry pulls need no login.
GitHub API calls (checking a `main@` commit, drift warnings) use `GH_TOKEN` or
`GITHUB_TOKEN` when set; unauthenticated calls are enough for a local build.

`scripts/test-fc-init.sh` checks selection against a fake registry and runs in
CI.

### Kibana and Elasticsearch pre-start cleanup

`docker-to-rootfs.sh` installs `scripts/firework-prestart` at
`/usr/local/bin/firework-prestart` in every image. Kibana and Elasticsearch
services name it first in their `kernel_args` command:

```text
init=/sbin/fc-init /usr/local/bin/firework-prestart /bin/tini -- /usr/local/bin/kibana-docker
```

It runs as the service user after `fc-init` drops privileges, removes a
Kibana UUID file that is not a valid UUID and an Elasticsearch keystore under
16 bytes (states an unclean stop can leave), then `exec`s the rest of the
command. It uses bash because dash, the `/bin/sh` of the 8.x images, drops
environment variables with dots in their names, such as `cluster.name`.
