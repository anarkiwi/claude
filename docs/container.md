# Container

`run.sh` builds and runs Claude Code interactively in a container that shares
credentials with the host, so bind-mounted paths keep correct ownership and
the client recognises the existing authenticated install.

## Identity

The container runs as the **invoking user**, which must be one of the shared
`claude` (default) or `ansible` identities — `run.sh` exits with an error for
anyone else. Those accounts exist with the same UID on every host, so SSH
keys, credentials and file ownership follow the account rather than the
machine, and no privilege escalation (`sudo`) is needed on the host side.

`CONTAINER_USER`/`UID` therefore come from `id -un`/`id -u`, `GID` from the
`sw` group shared by both identities, `DOCKER_GID` from the host `docker`
group, and `HOME_DIR` from `$HOME` — so the container home is the same path as
the host home and every `$HOME`-relative bind mount (`~/.claude`, `~/.ssh`,
`~/.gitconfig`, ...) lands in the right place with correct ownership. The
image's `ARG` defaults describe the `claude` identity; `run.sh` always passes
its own values.

To run a repo under the `ansible` identity, invoke `run.sh` as that user.

`sw` is the user's **primary** group in the container, and the default umask
is `002` (`/etc/login.defs`, `/etc/profile.d/umask.sh`, and `entrypoint.sh`
for the session itself, which is not a login shell). Anything a container
writes to `/scratch` is therefore group-writable and owned by `sw`, so the
other identity — and the other host — can write it too without a `chgrp`.

`USER` is set to `CONTAINER_USER` (the name), not a numeric UID: a numeric
value stops runc resolving supplementary groups (the `docker` group
disappears from `id -Gn`), and hadolint flags it either way (DL3066, ignored
in `.hadolint.yaml`) since it can't statically verify a build-arg value is
numeric.

## Image reuse

Each identity uses `claude-code:local-<user>` by default. `IMAGE` overrides
the tag. The launcher checks the Claude release on every run and reuses the
local image ID when the build inputs and platform match its labels. The
inputs include the Dockerfile, build context files, client checksum,
identity, home path, Docker group and base images. The SHA-256 sidecar in
the shared release cache avoids rereading the binary on each launch.

`AGENT_REFRESH_HOURS` defaults to 24. On expiry, a cache miss, or
`AGENT_REBUILD=1`, the launcher runs `docker build --pull` with normal
layer caching. Use `AGENT_REFRESH_HOURS=0` for a build on every launch.
`AGENT_TIMING=1` reports launcher phases and entrypoint time on stderr.

The `agent-base` target builds the common toolchain on the host's
`BASE_IMAGE`. Set `AGENT_BASE=registry/repository@sha256:<digest>` to use
a published toolchain instead. Select a matching CUDA variant on GPU hosts.

## Claude binary cache

The `claude` binary is ~300MB and a new release ships most days, so where it
comes from dominates build time. It is **not** downloaded inside the build:
Docker's layer cache is per-daemon, so every host paid for every release
separately. `run.sh` instead fetches it into a version-keyed cache on the
shared `/scratch` NFS mount and hands that directory to the build as a named
context:

    /scratch/tmp/claude-dist/<platform>/<version>/claude

The first host to see a release downloads it; the rest find it there and copy
it over the LAN. `--build-context claude-dist=<dir>` plus `COPY --from` means
the layer's cache key is the binary's *content*, so an unchanged version hits
the normal build cache with no `CACHEBUST` build-arg to guess at (hadolint
DL3022 is ignored inline: `--from` names a build context, not a stage).

The fetch verifies the SHA-256 from the release manifest — the same one
`install.sh` checks — and stages the download in a dot-directory, renaming it
into place only once it verifies, so another host can never see a version
directory holding a partial binary. Concurrent runs serialise on an `flock`
over the same mount. The result is laid out exactly as `install.sh` leaves it
(versioned file under `~/.local/share/claude/versions`, `~/.local/bin/claude`
symlinked to it), so the client's own update path still works.

If the version check is unreachable, `run.sh` falls back to the newest release
already cached rather than to a fresh download, so an offline host still
starts. That fallback is what the older versions are for, so the cache keeps
the newest five and prunes the rest — under the same lock, and only when a new
version actually lands, so a prune can neither race a fetch nor delete a
version another host is copying into a build.

## Build context

The build context is this repo, filtered by a tracked `.dockerignore` that
excludes everything (`*`) and re-includes only what `Dockerfile.claude` copies
from it: `entrypoint.sh`, `overlay.sh` and `settings.json`. Worktrees under
`.claude/worktrees/`, `.git` and caches therefore never reach the daemon, with
nothing generated at build time. Add each new local `COPY` source to both the allowlist and `IMAGE_FILES` in `run.sh`.

## Host keys

On each run, `run.sh` refreshes `~/.ssh/fleet/known_hosts` and
`~/.ssh/fleet/ssh_config` with agent-guards' `fleet/known_hosts.py`, run from
the image it has just built at `/usr/local/lib/agent-guards/fleet/known_hosts.py`
with the ansible inventory at `FLEET_INVENTORY` mounted read-only. It trusts
GitHub's published keys and every ssh host in the inventory's `FLEET_GROUP`; see
agent-guards' [docs/fleet.md](https://github.com/anarkiwi/agent-guards/blob/main/docs/fleet.md) for what is
scanned and how. `FLEET_INVENTORY`, `FLEET_GROUP` and `DNS_SEARCH` can be set
per host in `hosts/<hostname>.sh`.

The directory, not the files, is mounted read-only at `/etc/ssh/fleet`, so a
rename on the host is visible in a running session at once. That lets `run.sh`
start the session without waiting: only the first run, with no `known_hosts` to
fall back on, scans in the foreground; later runs refresh in the background,
logging to `~/.ssh/fleet/scan.log`. The image's
`/etc/ssh/ssh_config.d/10-known-hosts.conf` reads both and sets

    Include /etc/ssh/fleet/ssh_config
    GlobalKnownHostsFile /etc/ssh/fleet/known_hosts
    UserKnownHostsFile /dev/null
    StrictHostKeyChecking yes
    UpdateHostKeys no

ssh only ever reads a global known_hosts, so no session can add, rotate or
replace a trusted key, and a host outside the list fails at once with
`Host key verification failed` instead of prompting. To reach a new machine,
add it to the inventory; the next run's refresh picks it up.

## Mounts

All host-side sources are the invoking identity's `$HOME`.

- `~/.claude/.credentials.json` — each identity on each host keeps its own
  login; see [Credentials](#credentials) for why sharing one breaks.
- `~/.claude.json` and `~/.claude/settings.json` — seeded read-only; the
  entrypoint copies each to a writable in-container path, so session writes stay
  ephemeral and never touch the host. For settings it also overlays the image's
  canonical `settings.json` (see [Settings](#settings)).
- `/scratch`, `/etc/pip.conf`, `~/.config/gh` and `~/.gitconfig` (ro).
- A host-local directory holding the docker proxy's socket, at
  `/run/docker-proxy`; see [Docker](#docker).
- `~/.ssh` (ro, so the private keys cannot be altered from a session).
- `~/.ssh/fleet` at `/etc/ssh/fleet` (ro) — the only host keys the container
  trusts, and where each inventory name connects; see [Host keys](#host-keys).
- `/tmp` — host-backed per container name under `/scratch/tmp/<name>`, so the
  client's working files (scratchpads, task output) can be read live without
  `docker exec`. The entrypoint empties it at startup, apart from `venv`
  below, so a session never inherits the previous one's scratch, and the last
  session's files stay readable until the next run.
- `/tmp/venv` holds session-installed packages across restarts. The
  entrypoint repairs missing or dangling interpreter links in place. The
  overlay's site-packages precede the read-only `/opt/agent-venv`, which
  supplies pip, setuptools, wheel, NumPy, SciPy, scikit-learn, pylint,
  pysayme and PyYAML. Image console scripts in `/opt/agent-tools` use the session
  interpreter. Local installs and upgrades stay in the overlay.

`.credentials.json` is the only read-write host state, so a fresh login sticks;
config is read-only. Session state — conversations, history, memories — lives
only in the container and is discarded on exit. Auto-memory is written to
`/dev/shm/claude-memory` (`autoMemoryDirectory` in the image `settings.json`),
the container's private tmpfs, and the entrypoint deletes it and any default
`~/.claude/projects/*/memory` before starting the client, so every session
starts with no memories. `run.sh` always starts a `--remote-control` session named
`claude-<host>-<dir>`, with any args passed on to claude (give `--remote-control`
yourself to replace it); the prefix keeps these
containers apart from everything else in a host's `docker ps`, including the
ones a session starts for itself.

## Docker

The session has no host docker socket. `run.sh` starts
[socket-proxy](https://github.com/wollomatic/socket-proxy) as a sibling
container, `<name>.docker`, holding the host socket and serving a proxied one
in a `mktemp -d` directory on the host, which the session mounts at
`/run/docker-proxy`; the image links `/run/docker.sock` (so also
`/var/run/docker.sock`) to it, so the CLI, compose and the SDKs need no
configuration. The proxy runs as the identity's UID with the host `docker`
group, read-only, without capabilities or network, and is removed when the
session ends; a leftover from a crashed run is removed at the next start. Its
version is the `FROM` line of `Dockerfile.docker-proxy`, which exists so
dependabot tracks it.

Every API call passes except a bind mount whose host source is outside the
proxy's allowlist, which fails with `Forbidden`. That covers `-v`, `--mount
type=bind`, local volumes with `o=bind`, and `--volumes-from`. The allowlist is
computed on each run from the host filesystem as everything except

    /home  /root  /proc  /var/run  /run/docker.sock  $(realpath $HOME)

plus `/synology/ansible` for identities other than `ansible`, expanding only the ancestors of a denied path, so `/run` contributes its
entries other than `docker.sock`, and `/` itself is not allowed. So a container
an agent starts can neither write the identity's home, nor reach it through
`/proc/<pid>/root`, nor take the raw socket, which would bypass the proxy.

The one exception is `$(realpath $HOME)/.ssh`, appended to the allowlist so
tools such as finf-ansible can give their containers the identity's ssh keys.
The proxy cannot enforce `:ro`, so a container a session starts can bind
`~/.ssh` read-write even though the session's own mount of it is read-only.
Apart from that, the only host state under `~` the session can change is what
`run.sh` mounts for it: the credentials file and `~/.config/gh`. Read-only binds
of those paths are refused too.

The proxy is a request filter, not a sandbox. It does not resolve symlinks on
the host, so a link under an allowed directory that points into `/home` is
followed by the daemon; nor does it restrict `--privileged`, devices or host
namespaces. It does not cover remote hosts either: a session that reaches the
host over ssh (or `docker -H ssh://`) acts as the identity there.

## Remote builder

`run.sh` hands the session the identity's remote buildx builder, `finf-build`
unless `AGENT_BUILDER` (environment or `hosts/<hostname>.sh`) names another, an
empty value passing none. It runs agent-guards' `fleet/builder.py` from the
image it has just built (0.23.0 or later), which passes in the builder
definition, its TLS directories, the client key's group and each endpoint's
address as the host resolves it; the entrypoint writes the definition into the
container's buildx state. An identity or image without it is unaffected.

The default builder is unchanged: build on the remote one with

    docker buildx build --builder finf-build ...

or set `BUILDX_BUILDER=finf-build`. A result is loaded into the host daemon
only with `--load`. `tools/check-builder.sh` checks the hand-off.

## Settings

The image's `/usr/local/share/claude-settings.json` is canonical: this repo's
`settings.json` merged at build with the `hooks` of agent-guards'
`claude/hooks.json`, whose commands are the guards at
`/usr/local/lib/agent-guards/*.py` (see agent-guards'
[docs/clients.md](https://github.com/anarkiwi/agent-guards/blob/main/docs/clients.md)). The entrypoint merges it
over the host seed and it wins on conflict, so every container gets `auto`
permission mode, the shared allow list and the guards regardless of host
settings. The `permissions.allow` list and each event's hook list are unioned
rather than replaced, so host entries survive; host-only keys (e.g. `theme`)
pass through untouched.

The image sets git's system `core.hooksPath` to agent-guards'
`/usr/local/lib/agent-guards/git-hooks`, so every commit made in the container
runs its pre-commit check on the content actually recorded, then the repo's
own `.git/hooks/pre-commit`.

agent-guards' rendered `claude/CLAUDE.md` is copied into the image as the
container's global `~/.claude/CLAUDE.md`, so the shared coding directives reach
every client from version control rather than from a per-host, per-identity
file.

`tools/check-image.sh [IMAGE]` checks a built image against this checkout and
the pinned agent-guards image: every hook command is executable, the settings
are `settings.json` plus agent-guards' hooks, `~/.claude/CLAUDE.md` is
agent-guards' render, `agent-wait`, `pr-wait` and `fleet/known_hosts.py` run, and
`format_check.py` denies a commit of unformatted Python.

## Credentials

Claude Code persists its OAuth login to `~/.claude/.credentials.json`. That
file belongs to the **identity**, so every identity on every host keeps its
own.

Sharing one credential across containers is not merely untidy — it destroys
it. The OAuth refresh token rotates on refresh, so two containers using the
same file invalidate each other in turn until the client gives up and clears
it. This is not hypothetical: it wiped every stored login on the fleet on
2026-08-06, when the identity switch landed while this mount still pointed at
the invoking user's `$HOME`. The tell at the time was having to hand-widen
josh's credentials (`chgrp sw` / `chmod g+r`) so containers running as a
different UID could read them — a correctly-scoped credential never needs
that.

`run.sh` pre-creates the file before `docker run` sees it. This matters: docker silently materialises a **missing** bind-mount source
as a *root-owned directory*, which the container can then never log in to.
The optional mounts (`.claude.json`, `settings.json`) avoid this
by simply not mounting when absent; the credentials mount can't, since the
container needs somewhere to persist a fresh login, so it creates an empty
`0600` file instead. It also repairs the directory artifact if an earlier run
left one — via `rmdir`, which only succeeds when empty, so a real credentials
file is never at risk.

## Host-specific config

`run.sh` sources `hosts/<hostname>.sh` if it exists, before building the
image, so it can append to the `HOST_DOCKER_ARGS` array passed to `docker
run` or override `BASE_IMAGE` and the resource caps
(`PIDS_LIMIT`/`MEMORY_LIMIT`) — optionally keyed on `REPO_NAME` (the working
directory's basename) so an override applies to one repo only. This is how
host-specific extras are opted in without changing the default config.
Identity is not overridable here: it is the invoking user (see
[Identity](#identity)).

See `hosts/vek-x.sh`, which grants `--privileged` for that host's attached
audio/camera/serial/USB peripherals. `--privileged` bind-mounts the host's
entire `/dev`, so those nodes need no `-v` of their own — and must not get
one. Docker materialises a missing bind source as a root-owned *directory*,
so mounting `-v /dev/ttyACM0:/dev/ttyACM0` while that device happens to be
unplugged creates a directory at `/dev/ttyACM0` **on the host's devtmpfs**,
which then shadows the real character device for every program on the host,
not just the container, until it is `rmdir`'d and the device re-enumerated.
Mounting host `/dev` wholesale via `--privileged` also tracks hotplug, which
a per-node bind mount cannot: it pins one inode, so a replugged device leaves
the container holding a stale node.

## NAS ansible tree

`AGENT_SYNOLOGY=1` mounts `/synology/ansible` read-write at the same path, only
for the `ansible` identity. It defaults to 1 on the hosts whose
`hosts/<hostname>.sh` sets it (`vek-x`, `fogbank`) and 0 elsewhere; the
environment overrides either. `run.sh` exits if
`/synology/ansible/.ansible_vault_finf` is unreadable, so the host needs the
NAS (auto)mounted; `AGENT_SYNOLOGY=0` starts without it.

## GPU

`hosts/defroster.sh` is the GPU case: it adds `--gpus all` and swaps
`BASE_IMAGE` to `nvidia/cuda:<version>-cudnn-devel-ubuntu24.04`. The two go
together because they supply different halves. `--gpus` needs only
`nvidia-container-toolkit` on the host — *not* an `nvidia` entry in the
daemon's runtimes, which is why `docker info` listing only `runc` is not a
problem: dockerd's built-in GPU device driver calls
`nvidia-container-runtime-hook` itself, injecting the driver libraries,
`nvidia-smi` and the `/dev/nvidia*` nodes at container start. Nothing to mount
and nothing to `chmod` — unlike the peripherals above, those nodes arrive
world-accessible.

What the driver injection does *not* supply is anything above `libcuda`:
`nvcc`, the CUDA headers, cuDNN, the runtime that GPU wheels link against.
That is what the base image swap is for, `-devel` rather than `-runtime` so
code can be compiled in the container, not just run.

**Pin the image's CUDA version to the host driver's, and re-pin it on every
driver update.** defroster's driver (595.71.05) is a CUDA 13.2 driver, hence
the `13.2.1` image.

A newer image is not simply rejected — it is worse than that, it half-works.
The `nvidia/cuda` images ship `cuda-compat`, and `ldconfig` resolves
`libcuda.so.1` to the image's compat directory *ahead* of the driver's own, so
CUDA reports the image's version and code runs (verified with 13.3.1 on this
host: a kernel executed and `cudnnCreate` succeeded). But `cuda-compat`
forward compatibility is officially a datacenter-GPU feature, so on a GeForce
that is unsupported territory, and it is reached only by disabling a safety
check — see below. Matching versions avoids both.

The check is worth recognising because its failure is abrupt and its message
misleading. Each image declares e.g.
`NVIDIA_REQUIRE_CUDA "cuda>=13.3 ... driver>=595,driver<596"`, and
`nvidia-container-cli` enforces it at container init, before anything runs:

    nvidia-container-cli: requirement error: unsatisfied condition: cuda>=13.3,
    please update your driver to a newer version, or use an earlier cuda container

The driver clause passes; only the `cuda` one fails, because it is evaluated
against the kernel driver rather than against the compat libraries that would
actually serve `libcuda`. `-e NVIDIA_DISABLE_REQUIRE=1` suppresses it, which is
the documented escape hatch, but on a version-matched image the check passes on
its own and the override is just a disabled safety net.

So: a container that dies at init with `unsatisfied condition` is this check,
and a CUDA call that fails later is a compat pairing that should have been
version-matched.

Everything else in `Dockerfile.claude` is plain apt-on-noble and builds
unchanged on the CUDA image, which is itself derived from `ubuntu:24.04`.

## Device packages and permissions

The image includes `alsa-utils`, `v4l-utils` and `usbutils`, along with the
USB development headers. The entrypoint grants access to visible audio,
video, serial and USB device nodes.

## Zombie processes

`docker run` is passed `--init`, which runs Docker's built-in `tini` as the
container's real PID 1. `entrypoint.sh` execs `claude` as tini's child rather
than as PID 1 itself, so if `claude` orphans children (e.g. killing a Python
multiprocessing pool without waiting for its workers), tini reaps them
instead of leaving zombies.

## Resource caps

`docker run` is passed `--pids-limit` (default `128 * nproc`, at least
`4096`, guarding against runaway forks; threads count against it) and `--memory` (default: total host RAM minus 1G of headroom).
Both are plain shell variables (`PIDS_LIMIT`, `MEMORY_LIMIT`) set before
`hosts/<hostname>.sh` is sourced, so a host config can override either by
reassigning them, in addition to appending to `HOST_DOCKER_ARGS`.

The image sets `OMP_NUM_THREADS`, `MKL_NUM_THREADS`, `OPENBLAS_NUM_THREADS`,
`NUMEXPR_NUM_THREADS`, `NUMBA_NUM_THREADS` and `RAYON_NUM_THREADS` to `2`.
Unset, each numpy process (or Rust extension using rayon) sizes its pool to
the host's cores, so `pytest -n auto` alone can exhaust the pids limit, and
`claude` aborts when it cannot create a thread.
Raise them per command for a single process that should use more cores.

## APT proxy

Build time: APT transport is rewritten to `http` so a caching proxy can serve
hits; `signed-by` keyrings still verify Release signatures.
`download.docker.com` stays on `https` (CloudFront redirects `http`), so it
is not proxy-cacheable.

Run time: `run.sh` bind-mounts the host's apt proxy/cache config read-only,
if present (`/etc/apt/apt.conf.d/*proxy*`, `/etc/apt/apt.conf`), the same way
it mounts `/etc/pip.conf` for pip. Both apply to interactive installs.
