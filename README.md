# tape-archive

Wraps ltfs so you can archive a directory to an LTO tape with one command,
interactively, from systemd, or from a pipeline.

## Image

Published to `ghcr.io/brianporeilly/tape-archive`:

| Tag                  | Points at                                                      |
|----------------------|----------------------------------------------------------------|
| `latest`             | `main`, rebuilt weekly for Fedora package updates              |
| `X.Y.Z`              | a release (see [Releases](#releases-and-updates))              |
| `X.Y`, `X`           | the newest release in that line (`X` only from 1.0.0 on)        |
| `sha-<commit>`       | a specific commit                                              |
| `pr-<number>`        | a pull request, for testing on a host before merging           |

```sh
sudo podman pull ghcr.io/brianporeilly/tape-archive:latest
```

Pin `TAPE_IMAGE` to a release (e.g. `:0.1`) if you'd rather updates arrive only when you
choose. Release images aren't rebuilt weekly, so they only pick up Fedora package updates
in the next release.

To build locally instead (then set `TAPE_IMAGE=localhost/tape-archive:latest`):

```sh
sudo podman build -t localhost/tape-archive:latest .
```

The image is based on `fedora:44` and compiles the reference LTFS
(LinearTapeFileSystem/ltfs), so the binaries are `ltfs` and `mkltfs`
(not `altfs`). The LTFS release is pinned by `LTFS_REF` in the Containerfile; override it
with `--build-arg LTFS_REF=<tag|branch|commit>`.

## Install the host wrapper (Fedora CoreOS)

`/usr` is read-only; `/usr/local` is a symlink to `/var/usrlocal`.

```sh
sudo install -m 0755 tape-archive /var/usrlocal/bin/tape-archive
sudo tee /etc/tape-archive.env <<'EOF'
TAPE_IMAGE=ghcr.io/brianporeilly/tape-archive:latest
TAPE_DEVICE=/dev/sg1
TAPE_SOURCE=/var/mnt/data/to-archive
EOF
```

podman only pulls the image when it is missing; run `sudo podman pull "$TAPE_IMAGE"` to update.

## Use

```sh
tape-archive devices                           # list drives
tape-archive format --force --label ARC001     # DESTROYS tape contents
tape-archive archive --dry-run                 # preview
tape-archive archive --verify                  # copy, checksum-verify, unmount
tape-archive archive --dest 2026-photos --exclude '*.tmp'
tape-archive info                              # label, barcode, capacity, health (read-only)
tape-archive ls                                # read-only listing
tape-archive shell                             # mounted tape, interactive; clean unmount on exit
tape-archive raw                               # shell, no auto-mount (run ltfs yourself)

# one-off with a different source, without touching the env file:
TAPE_SOURCE=/var/mnt/other tape-archive archive
```

## NFS / SMB sources (tape drive on a different host)

The container only sees a bind mount, so it doesn't matter what filesystem is behind
`TAPE_SOURCE`. Mount the share on the tape host and point `TAPE_SOURCE` at it. Use a
static mount (fstab or a systemd `.mount` unit), not an automount:

```sh
sudo mount -t nfs -o ro,nfsvers=4.2 nas:/export/data /var/mnt/nfs-source
```

or let podman mount it as a named volume when the container starts (then
`TAPE_SOURCE=nfs-source`):

```sh
sudo podman volume create --driver local \
  -o type=nfs -o o=addr=nas.example.lan,ro,nfsvers=4.2 -o device=:/export/data nfs-source
```

Don't mount NFS inside the image itself: it needs more privileges and adds nothing over
the podman volume.

Things to get right:

- **Root squash.** The container runs as root, which most NFS servers map to `nobody`, so
  files that aren't world-readable fail to copy (rsync exits non-zero and the run fails).
  Export the share read-only without root squash, restricted to the tape host:
  `/export/data  tapehost.lan(ro,no_root_squash)`. On ZFS:
  `zfs set sharenfs='ro=@10.0.0.5/32,no_root_squash' pool/data`.
- **Mount ordering.** If the share isn't mounted, the mount point is just an empty
  directory. `tapectl archive` refuses an empty source (`--allow-empty` overrides).
  Also set `RequiresMountsFor=` in `tape-archive.service`, and/or
  `TAPE_REQUIRE_MOUNT=1` in `/etc/tape-archive.env` so the wrapper refuses to archive
  unless `TAPE_SOURCE` is a mount point. Set it to a path instead of `1` when `TAPE_SOURCE`
  is a subdirectory of the share.
- **Automounts.** A share that autofs mounts after the container starts won't appear inside
  it (the bind mount would need `rslave` propagation). Use a static mount.

## Walkthrough: NAS on one host, tape drive on another

An end-to-end example. The tape host runs Fedora CoreOS at `10.0.0.20`, and the NAS
exports the ZFS dataset `tank/data` as `nas.lan:/tank/data`. Substitute your own names and
addresses.

**1. On the NAS: export read-only, without root squash, to the tape host only.**

Plain Linux `/etc/exports`, then `exportfs -ra`:

```
/tank/data  10.0.0.20(ro,no_root_squash,no_subtree_check)
```

With ZFS-managed shares:

```sh
zfs set sharenfs='ro=@10.0.0.20/32,no_root_squash' tank/data
```

On TrueNAS, set "Maproot User" to `root` on the share and limit it to the tape host's IP.

**2. On the tape host: a static NFS mount as a systemd unit.** The unit's file name has to
match the mount path, so `/var/mnt/nas` is `var-mnt-nas.mount`:

```ini
# /etc/systemd/system/var-mnt-nas.mount
[Unit]
Description=NAS data (read-only) for tape archiving
After=network-online.target
Wants=network-online.target

[Mount]
What=nas.lan:/tank/data
Where=/var/mnt/nas
Type=nfs
Options=ro,nfsvers=4.2,hard,nconnect=4,_netdev

[Install]
WantedBy=multi-user.target
```

```sh
sudo mkdir -p /var/mnt/nas
sudo systemctl daemon-reload
sudo systemctl enable --now var-mnt-nas.mount
sudo ls /var/mnt/nas    # should list files and directories even if they aren't world-readable
```

`nconnect=4` opens several TCP connections to the NAS, which helps throughput on 10 GbE.

**3. `/etc/tape-archive.env`:**

```sh
TAPE_IMAGE=ghcr.io/brianporeilly/tape-archive:latest
TAPE_DEVICE=/dev/sg1
TAPE_SOURCE=/var/mnt/nas
TAPE_REQUIRE_MOUNT=1
TAPE_MIN_RATE=50
LTFS_OPTS=max_pool_size=4096,min_pool_size=1024
```

If you only archive a subfolder, use `TAPE_SOURCE=/var/mnt/nas/photos` with
`TAPE_REQUIRE_MOUNT=/var/mnt/nas`. The `LTFS_OPTS` line gives LTFS a 1–4 GiB write buffer.

**4. Make the timer-driven job wait for the mount.** Run
`sudo systemctl edit tape-archive.service` and add:

```ini
[Unit]
RequiresMountsFor=/var/mnt/nas
```

**5. First run:**

```sh
tape-archive devices
tape-archive format --force --label ARC001     # new tape only: erases everything on it
tape-archive archive --dry-run                 # checks the mount and what rsync would copy
tape-archive archive --verify --dest 2026-11-full
```

`--dry-run` skips the speed test. The first real run checks the NAS read speed before it
touches the tape. Don't archive while the pool is resilvering or scrubbing, because the
backup competes with it for the disks.

**Optional: archive from a ZFS snapshot.** Files that change during a multi-hour copy can
end up on tape half-written. Copying from a snapshot avoids that:

```sh
# on the NAS
zfs snapshot tank/data@tape-2026-11
# on the tape host
TAPE_SOURCE=/var/mnt/nas/.zfs/snapshot/tape-2026-11 TAPE_REQUIRE_MOUNT=/var/mnt/nas \
  tape-archive archive --verify --dest 2026-11-full
```

This only works if the NAS lets NFS clients see the `.zfs` directory. That usually works,
but some NAS setups hide it.

## Throughput and shoe-shining

An LTO drive has to be fed at least its minimum speed-matched rate. Below that it stops,
rewinds and restarts repeatedly ("shoe-shining"), which is slow and wears the tape and
heads. The floor is roughly a third of native speed; check your drive's datasheet:

| Generation | Native MB/s | Approx. minimum MB/s |
|------------|-------------|----------------------|
| LTO-5      | 140         | 40–50                |
| LTO-6      | 160         | 40–55                |
| LTO-7      | 300         | 80–100               |
| LTO-8      | 360         | ~110                 |

`tapectl archive` guards against this in two ways. Both use `TAPE_MIN_RATE`, in decimal
MB/s; the default is `50`, and `0` turns both off:

- **Pre-check.** Before the tape is mounted, it reads the source for
  `TAPE_SPEED_TEST_SECS` (default 20 s) in directory order, small files included. If the
  rate is below the minimum, it fails without touching the tape. Skip it for one run with
  `--no-speed-check`. Set `TAPE_SPEED_CHECK=warn` to only log a warning, or `off` to disable
  it. Recently read data may be cached, which makes the result optimistic; `--exclude`
  patterns aren't applied to the test; and a source smaller than the test window isn't
  judged. Read errors during the test (e.g. root squash) are logged.
- **During the copy.** Throughput is measured from rsync's progress output over 5-second
  windows, with stalls counted as slow. A warning is logged when it stays
  below the minimum for `TAPE_SLOW_WARN_SECS` (default 60 s; repeated at most every
  10 minutes), and a summary at the end says how long it was slow. When not on a terminal
  (systemd), progress is logged every `TAPE_PROGRESS_SECS` (default 60 s) instead of
  continuously.

If the source can't keep up:

- **Many small files** are the usual cause: each file costs an NFS round trip and an LTFS
  index entry. Archiving a tarball of small-file trees is faster and kinder to the drive.
- **Raise the LTFS write cache.** It is only 50 MiB by default (about 0.4 s at LTO-5 speed).
  `LTFS_OPTS=max_pool_size=4096,min_pool_size=1024` (sizes in MiB) uses 1–4 GiB of RAM to
  ride out short slow patches.
- **Stage to local disk** on the tape host first, then archive from there.

## Scheduling

```sh
sudo install -m 0644 tape-archive.service tape-archive.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now tape-archive.timer
journalctl -u tape-archive -f
```

For pipelines, call `tape-archive archive --verify` (non-zero exit on any failure, including
verification mismatches). Run `sudo systemctl start tape-archive.service` for an on-demand
run using the same config.

## Development

PRs run:

- **shellcheck** on the scripts, and **actionlint** on the workflows.
- **An image build and smoke test.** The image is pushed as `pr-<number>`.
- **Integration tests** (`tests/run.sh`), run inside the built image. They drive `tapectl`
  end to end, with a fake `ltfs` that bind-mounts a directory instead of a drive. They
  cover:
  - archive and `--verify`, including verify catching a difference
  - the empty-source guard
  - setting validation
  - the speed check in fail, warn and off modes
  - slow-transfer warnings
  - SIGTERM mid-copy, and during a busy unmount
- **renovate-config-validator**, when `renovate.json` changes.
- **A PR title check** (see below).

To run the integration tests locally:

```sh
podman build -t tape-archive:ci .
sudo podman run --rm --privileged -v "$PWD/tests:/tests:ro,Z" --entrypoint /tests/run.sh tape-archive:ci
# or directly on a Linux host with rsync and gawk, as root; an optional filter picks tests:
sudo TAPECTL="$PWD/tapectl" tests/run.sh sigterm
```

## Releases and updates

Releases are cut by [release-please](https://github.com/googleapis/release-please) from
[conventional commits](https://www.conventionalcommits.org/):

- PRs are squash-merged, and the PR title becomes the commit message, so the title must
  be a conventional commit. The `pr-title` check enforces this.
  - `fix: ...` produces a patch release.
  - `feat: ...` produces a minor release.
  - `feat!: ...`, or a `BREAKING CHANGE:` footer, produces a major release. Before 1.0.0
    it produces a minor release instead.
  - `docs:`, `ci:` and `chore:` don't produce a release.
- release-please keeps a "chore(main): release X.Y.Z" PR open with the version bump and
  `CHANGELOG.md`. Merging it does three things:
  - tags `vX.Y.Z`
  - creates the GitHub release
  - publishes the `X.Y.Z`, `X.Y` and `X` image tags (`.github/workflows/release.yml`)
- To choose a version yourself, e.g. to go to 1.0.0, add a `Release-As: 1.0.0` footer to a
  commit message.

[Renovate](https://docs.renovatebot.com/) opens PRs for:

- new Fedora releases (the `FEDORA_VERSION` ARG)
- new LTFS releases (`LTFS_REF`)
- GitHub Actions versions

Fedora and LTFS updates change the image, so they're titled `fix(deps): ...` and produce a
patch release when merged. Action updates are `ci(deps): ...` and don't.

## Checking a tape

`tape-archive info` mounts the tape read-only and prints what LTFS reports about it, then
unmounts:

```
Volume
  Label:                    ARC001
  Barcode:                  ARC001L5
  Volume serial:            ARC001
  UUID:                     1b2c3d4e-...
  Formatted:                2026-12-01T10:00:00.000000000Z
  ...
Capacity (data partition)
  Total:                    1430000 MiB (1.50 TB)
  Free:                     1072500 MiB (1.12 TB)
  Used:                     357500 MiB (0.37 TB) 25%
Health
  Tape alerts:              none
  Loads:                    12
  MB written / read:        400000 / 380000
  Write errors (rec/perm):  3 / 0
  Read errors (rec/perm):   1 / 0
```

- **Label** is the name set with `format --label`.
- **Barcode** comes from the cartridge memory. Fields LTFS can't report show as `-`.
- **Tape alerts** that aren't `none` are TapeAlert flags raised by the drive.
- **Permanent write errors** also log a warning: consider retiring that cartridge.

The values are LTFS's `user.ltfs.*` extended attributes on the root of the mount. Inside
`tape-archive shell` you can read any of them, e.g.
`getfattr -n user.ltfs.volumeName /mnt/tape`.

## Notes

- Unmounting is what writes the LTFS index. `tapectl` always unmounts on exit/SIGTERM and the
  wrapper sets a long `--stop-timeout`. Don't `kill -9` it mid-write.
- LTFS is append-only: deleting or overwriting files on tape does not free space. rsync is run
  with `--whole-file --no-inplace` and without perms/owners (LTFS doesn't store them).
- `/dev/sg1` can renumber across reboots; check with `tape-archive devices` or use a udev rule
  for a stable symlink and set `TAPE_DEVICE` to it.
- `--verify` reads the whole archive back from tape, which roughly doubles runtime.
