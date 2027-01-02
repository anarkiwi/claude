#!/usr/bin/env bash
# Build and run Claude Code interactively in a container that *is* the invoking
# user: one of the shared "claude" (default) or "ansible" identities, whose
# UID/GID and home directory path carry into the container unchanged, so every
# bind-mounted path keeps correct ownership without any privilege escalation.
# /scratch, apt/pip proxy config and the identity's ~/.ssh, ~/.config/gh and
# ~/.gitconfig are mounted in, and docker is reached through a proxy that keeps
# the containers a session starts from binding /home (see DOCKER PROXY below).
#
# Credentials come from the identity's own ~/.claude and are the only host state
# mounted read-write, so a login inside the container persists -- see the CREDS
# block below for why each identity on each host keeps its own. Config
# (~/.claude.json, settings.json) is mounted read-only and copied to writable
# paths by the entrypoint, so the client recognises the existing install; the
# global CLAUDE.md comes from agent-guards via the image; session state
# (conversations, history, memories) lives in the container and is discarded
# when it exits. /tmp is host-backed so it can be inspected from outside, and
# is emptied at startup rather than carried over, except for the venv that
# lives in it.
set -euo pipefail

# Resolve this script's own directory so the build always targets the claude
# Dockerfile, regardless of the caller's working directory. dirname "$0" alone
# yields "." when $0 has no directory component, which would build whatever
# Dockerfile happens to sit in the caller's cwd.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=launcher.sh
source "${SCRIPT_DIR}/launcher.sh"

# The container identity is the invoking user, and only the shared identities
# qualify: they exist with the same UID/GID on every host, so SSH keys,
# credentials and file ownership follow the account rather than the machine.
# Running as anyone else would mount a $HOME the container user cannot own.
CONTAINER_USER="$(id -un)"
case "${CONTAINER_USER}" in
claude | ansible) ;;
*)
    echo "!! run.sh must run as claude (default) or ansible, not ${CONTAINER_USER}" >&2
    exit 1
    ;;
esac
CONTAINER_UID="$(id -u)"
# "sw" is the group shared by both identities, so what one writes stays
# writable by the other.
CONTAINER_GID="$(getent group sw | cut -d: -f3)"

IMAGE="${IMAGE:-claude-code:local-${CONTAINER_USER}}"
DOCKER_GID="$(getent group docker | cut -d: -f3)"

# Seed the host's top-level ~/.claude.json read-only so the client recognises
# the existing install (onboarding/account state); the entrypoint copies it to a
# writable in-container path, so session writes stay ephemeral. Only mount it if
# it exists, otherwise docker would create a stray directory on the host.
SEED_MOUNT=()
if [[ -f "${HOME}/.claude.json" ]]; then
    SEED_MOUNT=(-v "${HOME}/.claude.json:${HOME}/.claude.json.seed:ro")
fi

# Seed the host settings.json read-only; the entrypoint copies it to a writable
# path and merges the image's hooks block in, so session writes stay ephemeral.
SETTINGS_MOUNT=()
if [[ -f "${HOME}/.claude/settings.json" ]]; then
    SETTINGS_MOUNT=(-v "${HOME}/.claude/settings.json:${HOME}/.claude/settings.json.seed:ro")
fi

# The claude binary is cached on the shared /scratch mount, keyed by platform
# and version, and handed to the build as a named context rather than
# downloaded inside it. Docker's layer cache is per-daemon; this cache is one
# filesystem the whole fleet shares, so the first host to see a release fetches
# it and the rest copy it over the LAN. A few older versions are kept to back
# the offline fallback below, and pruned past that.
CLAUDE_RELEASES=https://downloads.claude.ai/claude-code-releases
case "$(uname -m)" in
x86_64) CLAUDE_PLATFORM=linux-x64 ;;
aarch64) CLAUDE_PLATFORM=linux-arm64 ;;
*)
    echo "!! unsupported architecture $(uname -m)" >&2
    exit 1
    ;;
esac
CLAUDE_DIST=/scratch/tmp/claude-dist
CLAUDE_CACHE="${CLAUDE_DIST}/${CLAUDE_PLATFORM}"
# Cached releases to retain (see the prune below): enough that a host still on
# an older image, or one that has lost the version check, finds something to
# fall back to, without the cache growing without bound.
CLAUDE_KEEP=5
for CACHE_DIR in "${CLAUDE_DIST}" "${CLAUDE_CACHE}"; do
    mkdir -p "${CACHE_DIR}"
    # Group-writable and setgid, so the version directories and lock file below
    # stay in the shared group whichever identity creates them. Applied every
    # run rather than only on create: a run that died between the mkdir and
    # here would otherwise leave a directory the other identity can never write
    # to. Failure is ignored because the case that causes it -- the directory
    # belongs to the other identity -- is also the case where it is already
    # correct.
    chgrp sw "${CACHE_DIR}" 2>/dev/null || true
    chmod g+ws "${CACHE_DIR}" 2>/dev/null || true
done

CLAUDE_VERSION="$(curl -fsSL --max-time 5 "${CLAUDE_RELEASES}/latest" 2>/dev/null || true)"
if [[ ! "${CLAUDE_VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; then
    # Version check failed, or returned something that isn't a version (an
    # error page). Fall back to the newest release already cached, so an
    # unreachable network costs nothing at all rather than a rebuild. sort -V,
    # so 2.1.9 doesn't outrank 2.1.10.
    shopt -s nullglob
    CACHED=("${CLAUDE_CACHE}"/*/claude)
    shopt -u nullglob
    if [[ ${#CACHED[@]} -eq 0 ]]; then
        echo "!! ${CLAUDE_RELEASES} unreachable and ${CLAUDE_CACHE} is empty" >&2
        exit 1
    fi
    CLAUDE_VERSION="$(printf '%s\n' "${CACHED[@]%/claude}" | sed 's|.*/||' | sort -V | tail -1)"
    echo "?? version check failed, using cached claude ${CLAUDE_VERSION}" >&2
fi

if [[ ! -x "${CLAUDE_CACHE}/${CLAUDE_VERSION}/claude" ]]; then
    LOCK="${CLAUDE_DIST}/.lock"
    [[ -f "${LOCK}" ]] || install -m 0664 /dev/null "${LOCK}"
    # flock (NFSv4 has real locking) so hosts starting together fetch once
    # between them; the test is repeated inside because the winner of the race
    # populates the cache while the others wait on the lock.
    (
        flock 9
        if [[ ! -x "${CLAUDE_CACHE}/${CLAUDE_VERSION}/claude" ]]; then
            echo ">> fetching claude ${CLAUDE_VERSION} (${CLAUDE_PLATFORM})" >&2
            # Checksum from the release manifest, the same one install.sh
            # verifies against, extracted without jq since the host may not
            # have it. The ":{" in the key pattern keeps "linux-x64" from
            # matching the "linux-x64-musl" entry.
            SHA="$(curl -fsSL "${CLAUDE_RELEASES}/${CLAUDE_VERSION}/manifest.json" |
                tr -d ' \n' |
                grep -o "\"${CLAUDE_PLATFORM}\":{[^}]*}" |
                grep -o '"checksum":"[a-f0-9]\{64\}"' | cut -d'"' -f4)"
            if [[ ! "${SHA}" =~ ^[a-f0-9]{64}$ ]]; then
                echo "!! no ${CLAUDE_PLATFORM} checksum in the ${CLAUDE_VERSION} manifest" >&2
                exit 1
            fi
            # Staged in a dot-directory and renamed only once the checksum
            # verifies: a version directory is therefore never visible to
            # another host holding a partial or unverified binary, and the
            # dot prefix keeps a crashed run's leftovers out of the glob above.
            STAGE="${CLAUDE_CACHE}/.stage.$$"
            trap 'rm -rf "${STAGE}"' EXIT
            mkdir -p "${STAGE}"
            curl -fsSL --retry 3 -o "${STAGE}/claude" \
                "${CLAUDE_RELEASES}/${CLAUDE_VERSION}/${CLAUDE_PLATFORM}/claude"
            echo "${SHA}  ${STAGE}/claude" | sha256sum -c - >/dev/null
            printf '%s\n' "${SHA}" >"${STAGE}/sha256"
            chmod 0755 "${STAGE}/claude"
            # Group-writable so the prune below works whichever identity
            # fetched the version being removed.
            chmod 2775 "${STAGE}"
            mv "${STAGE}" "${CLAUDE_CACHE}/${CLAUDE_VERSION}"

            # Each release is a whole binary, so the cache needs a bound.
            # Pruning here rather than every run means it costs nothing except
            # when a new version actually lands, and the lock held over it
            # keeps a prune from deleting a version another host is copying
            # into a build right now.
            shopt -s nullglob
            CACHED=("${CLAUDE_CACHE}"/*/claude)
            shopt -u nullglob
            printf '%s\n' "${CACHED[@]%/claude}" | sed 's|.*/||' | sort -V |
                head -n "-${CLAUDE_KEEP}" |
                while read -r stale; do
                    # Empty-name guard, paired with the :? below: an empty
                    # CACHED expands to one empty line, which would point this
                    # rm at the whole cache rather than at one version.
                    if [[ -n "${stale}" ]]; then
                        rm -rf "${CLAUDE_CACHE:?}/${stale}"
                    fi
                done
        fi
    ) 9>"${LOCK}"
fi

DIST="${CLAUDE_CACHE}/${CLAUDE_VERSION}"
SHA=
if [[ -f "${DIST}/sha256" && ! "${DIST}/claude" -nt "${DIST}/sha256" ]]; then
    SHA=$(<"${DIST}/sha256")
fi
if [[ ! ${SHA} =~ ^[a-f0-9]{64}$ ]]; then
    SHA=$(sha256sum "${DIST}/claude")
    SHA=${SHA%% *}
    if marker=$(mktemp "${DIST}/.sha256.XXXXXXXX" 2>/dev/null); then
        printf '%s\n' "${SHA}" >"${marker}"
        chmod 0644 "${marker}"
        mv -fT "${marker}" "${DIST}/sha256"
    fi
fi
agent_phase "Claude release"

HOST="$(hostname -s)"
REPO_NAME="$(basename "$(pwd)")"

# The container and its Remote Control session share one name:
# claude-<host>-<dir>. The prefix keeps these apart from everything else on a
# host's docker ps, and from the containers a session itself starts.
NAME="claude-${HOST}-${REPO_NAME}"

# The terminal's title is the container name, written here and nowhere else:
# the client's own title updates are switched off in the image, so a window
# always says which container it holds, and "(exited)" once it is gone.
set_title() {
    if [[ -t 1 ]]; then
        printf '\033]0;%s\007' "$1"
    fi
}
set_title "${NAME}"

# Resource caps, overridable per host (see below): --pids-limit guards
# against runaway forks (relevant to the --init/zombie-reaping note further
# down) and counts threads, so it scales with cores: a parallel test run
# starts a worker per core, each with its own thread pools, and claude aborts
# outright when it cannot create a thread. MEMORY_LIMIT defaults to all host
# RAM minus 1G of headroom for the host itself.
PIDS_LIMIT="${PIDS_LIMIT:-$(( $(nproc) * 128 > 4096 ? $(nproc) * 128 : 4096 ))}"
HOST_MEM_BYTES="$(free -b | awk '/^Mem:/{print $2}')"
MEMORY_LIMIT="${MEMORY_LIMIT:-$(( (HOST_MEM_BYTES - 1073741824) / 1048576 ))m}"

# Search domain for short names, so "ssh fogbank" resolves to fogbank.finf.
# The hosts' own resolv.conf carries no search domain for docker to inherit.
DNS_SEARCH="${DNS_SEARCH:-finf}"

# Ansible inventory, beside its group_vars and host_vars, and the group of it
# whose ssh hosts the container trusts and can reach by name (see the host keys
# block below).
FLEET_INVENTORY="${FLEET_INVENTORY:-/scratch/claude/anarkiwi/infra/finf-ansible/inventory/hosts.yml}"
FLEET_GROUP="${FLEET_GROUP:-all}"

# Base image, likewise overridable per host: a GPU host builds on an NVIDIA
# CUDA image so the toolkit is present alongside the driver docker injects.
BASE_IMAGE="${BASE_IMAGE:-ubuntu:24.04}"

# Host-specific docker flags (e.g. --privileged, --gpus) live in
# hosts/<hostname>.sh and are opt-in per host; the default config adds none.
# The same file can override BASE_IMAGE/PIDS_LIMIT/MEMORY_LIMIT or push more
# entries onto HOST_DOCKER_ARGS, keyed on REPO_NAME where an override should
# apply to one repo only. See hosts/vek-x.sh and hosts/defroster.sh.
HOST_DOCKER_ARGS=()
HOST_CONFIG="${SCRIPT_DIR}/hosts/${HOST}.sh"
if [[ -f "${HOST_CONFIG}" ]]; then
    # shellcheck disable=SC1090
    source "${HOST_CONFIG}"
fi

# The ansible tree on the NAS. The -r test triggers its automount, and keeps
# docker from creating a missing bind source.
if [[ ${AGENT_SYNOLOGY:-0} == 1 && ${CONTAINER_USER} == ansible ]]; then
    if [[ ! -r /synology/ansible/.ansible_vault_finf ]]; then
        echo '!! /synology/ansible/.ansible_vault_finf is unreadable: mount the NAS or set AGENT_SYNOLOGY=0' >&2
        exit 1
    fi
    HOST_DOCKER_ARGS+=(-v /synology/ansible:/synology/ansible)
fi

AGENT_BASE=${AGENT_BASE:-agent-base}
if [[ ${AGENT_BASE} != agent-base && ! ${AGENT_BASE} =~ ^[^[:space:]]+@sha256:[a-f0-9]{64}$ ]]; then
    echo '!! AGENT_BASE must be a digest-pinned image' >&2
    exit 1
fi
# shellcheck disable=SC2034
IMAGE_FILES=(entrypoint.sh overlay.sh settings.json .dockerignore)
agent_image "${IMAGE}" Dockerfile.claude "${CLAUDE_PLATFORM}:${SHA}" \
    --build-arg "AGENT_BASE=${AGENT_BASE}" \
    --build-arg "BASE_IMAGE=${BASE_IMAGE}" \
    --build-arg "CONTAINER_USER=${CONTAINER_USER}" \
    --build-arg "UID=${CONTAINER_UID}" \
    --build-arg "GID=${CONTAINER_GID}" \
    --build-arg "DOCKER_GID=${DOCKER_GID}" \
    --build-arg "HOME_DIR=${HOME}" \
    --build-arg "CLAUDE_VERSION=${CLAUDE_VERSION}" \
    --build-context "claude-dist=${DIST}"
agent_phase "image"

# BUILDER: the identity's remote buildx builder (AGENT_BUILDER, default
# finf-build) as docker run options, from agent-guards' fleet/builder.py in the
# image just built; none where the identity has no such builder. -I keeps the
# host's python from importing out of the project directory.
BUILDER_ARGS=()
mapfile -d '' BUILDER_ARGS < <(
    docker run --rm --network none --entrypoint cat "${IMAGE}" \
        /usr/local/lib/agent-guards/fleet/builder.py 2>/dev/null |
        python3 -I - args ${AGENT_BUILDER+"${AGENT_BUILDER}"})

agent_phase "builder"

# Every session is a Remote Control session under NAME; arguments are passed to
# claude after it (e.g. --resume <id>). Supplying --remote-control (or --rc)
# yourself replaces the default.
RUN_ARGS=("$@")
HAVE_RC=0
for arg in "${RUN_ARGS[@]}"; do
    case "${arg}" in
    --remote-control | --remote-control=* | --rc | --rc=*) HAVE_RC=1 ;;
    esac
done
if [[ ${HAVE_RC} -eq 0 ]]; then
    RUN_ARGS=(--remote-control "${NAME}" "${RUN_ARGS[@]}")
fi

# Host-side mount for the container's /tmp, one dir per container name, created
# group-writable on first run. It is on the host so the client's working files
# (scratchpads, task output) can be read without exec'ing into the container;
# the entrypoint empties it at startup, so a session never inherits the
# previous one's state, and the last session's files stay readable until the
# next run. The venv lives in there too, at /tmp/venv, which the entrypoint
# skips when it empties the rest.
CONTAINER_DIR="/scratch/tmp/${NAME}"
if [[ ! -d "${CONTAINER_DIR}" ]]; then
    mkdir -p "${CONTAINER_DIR}"
    chgrp sw "${CONTAINER_DIR}"
    chmod g+w "${CONTAINER_DIR}"
fi

# The container trusts host keys only from FLEET_DIR, mounted read-only at
# /etc/ssh/fleet (see the image's ssh_config): a known_hosts of GitHub's
# published keys plus a scan of every ssh host in the inventory's FLEET_GROUP,
# at the address and port ansible resolves for it, and an ssh_config sending
# each inventory name to that same address, port and options -- so "ssh
# numbers" works as "ssh fogbank" does, and nothing in the session can change
# what is trusted. The scan is agent-guards' fleet/known_hosts.py, run from the
# image just built, which carries it and its YAML parser, and replaces each
# file by rename; with the directory, not the files, mounted, the session picks
# up a refresh as soon as it lands. So only the first run, with nothing to fall
# back on, waits for it; later runs refresh in the background, logging to
# FLEET_DIR/scan.log. A host that does not answer keeps its previous entries.
FLEET_DIR="${HOME}/.ssh/fleet"
install -d -m 0700 "${HOME}/.ssh"
install -d -m 0700 "${FLEET_DIR}"
if [[ -r "${FLEET_INVENTORY}" ]]; then
    SCAN=(docker run --rm --entrypoint python3 --dns-search "${DNS_SEARCH}"
        -v "$(dirname "${FLEET_INVENTORY}"):/fleet/inventory:ro"
        -v "${FLEET_DIR}:/fleet/out"
        "${IMAGE}" /usr/local/lib/agent-guards/fleet/known_hosts.py
        "/fleet/inventory/$(basename "${FLEET_INVENTORY}")" /fleet/out
        --group "${FLEET_GROUP}" --domain "${DNS_SEARCH}")
    if [[ -s "${FLEET_DIR}/known_hosts" ]]; then
        setsid "${SCAN[@]}" </dev/null >"${FLEET_DIR}/scan.log" 2>&1 &
    else
        "${SCAN[@]}" </dev/null || echo "?? fleet host key scan failed" >&2
    fi
else
    echo "?? ${FLEET_INVENTORY} unreadable, keeping ${FLEET_DIR}" >&2
fi

# Claude Code persists its OAuth login to ~/.claude/.credentials.json, which
# belongs to the identity: the OAuth refresh token rotates on refresh, so two
# containers sharing one file invalidate each other until the client gives up
# and clears it (see docs/container.md#credentials).
#
# The source must exist as a file BEFORE docker sees it: docker silently
# materialises a missing bind-mount source as a root-owned DIRECTORY, which the
# container can then never log in to. Same reasoning as the -f guards on the
# seed mounts.
CREDS="${HOME}/.claude/.credentials.json"
# Clean up exactly that failure mode if an earlier run left one behind.
# rmdir only succeeds on an empty directory, so a real credentials file (or a
# directory with anything in it) is never at risk here.
if [[ -d "${CREDS}" ]]; then
    rmdir "${CREDS}" 2>/dev/null || {
        echo "!! ${CREDS} is a non-empty directory -- inspect it by hand" >&2
        exit 1
    }
fi
if [[ ! -f "${CREDS}" ]]; then
    install -d -m 0700 "$(dirname "${CREDS}")"
    install -m 0600 /dev/null "${CREDS}"
fi

# Mount the host's apt proxy/cache config read-only, if present, so runtime
# apt-get installs go through the same proxy as the host
# -- mirrors the pip.conf mount below for pip.
APT_PROXY_MOUNTS=()
while IFS= read -r -d '' path; do
    APT_PROXY_MOUNTS+=(-v "${path}:${path}:ro")
done < <(find /etc/apt/apt.conf.d -maxdepth 1 -iname '*proxy*' -print0 2>/dev/null)
if [[ -f /etc/apt/apt.conf ]]; then
    APT_PROXY_MOUNTS+=(-v /etc/apt/apt.conf:/etc/apt/apt.conf:ro)
fi

agent_phase "mounts and host keys"

# DOCKER PROXY: the session never sees the host's docker socket, only a
# socket-proxy in front of it whose bind-mount allowlist covers the host
# filesystem except the paths in DENY. A container the session starts can
# therefore neither write the identity's home -- the read-write mounts above
# are this script's, not the session's -- nor take the raw socket, nor reach
# either through /proc/<pid>/root. The allowlist is every directory entry that
# does not lead to a denied path, expanded only along the ancestors of one,
# since the proxy matches binds by path prefix. ~/.ssh is re-allowed so tools
# like finf-ansible can hand the identity's keys to their own containers.
DENY=(/home /root /proc /var/run /run/docker.sock
    "$(realpath "${HOME}")" "$(realpath /var/run/docker.sock)")
[[ ${CONTAINER_USER} == ansible ]] || DENY+=(/synology/ansible)
bind_allow() {
    local child deny
    while IFS= read -r -d '' child; do
        for deny in "${DENY[@]}"; do
            [[ "${child}" == "${deny}" ]] && continue 2
        done
        for deny in "${DENY[@]}"; do
            if [[ "${deny}" == "${child}/"* ]]; then
                bind_allow "${child}"
                continue 2
            fi
        done
        printf '%s\n' "${child}"
    done < <(find "$1" -mindepth 1 -maxdepth 1 -print0)
}
PROXY_IMAGE="$(awk '/^FROM/{print $2}' "${SCRIPT_DIR}/Dockerfile.docker-proxy")"
PROXY_NAME="${NAME}.docker"
# Host-local, not under /scratch: a unix socket is only reachable on the host
# that made it.
PROXY_DIR="$(mktemp -d)"
docker rm -f "${PROXY_NAME}" >/dev/null 2>&1 || true
trap 'docker rm -f "${PROXY_NAME}" >/dev/null 2>&1; rm -rf "${PROXY_DIR}"' EXIT
docker run -d --name "${PROXY_NAME}" \
    --user "${CONTAINER_UID}:${DOCKER_GID}" \
    --read-only --cap-drop ALL --security-opt no-new-privileges --network none \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v "${PROXY_DIR}:/run/proxy" \
    "${PROXY_IMAGE}" \
    -proxysocketendpoint=/run/proxy/docker.sock \
    -proxysocketendpointfilemode=0600 \
    "-allowbindmountfrom=$(bind_allow / | paste -sd,),$(realpath "${HOME}")/.ssh" \
    '-allowGET=.*' '-allowHEAD=.*' '-allowPOST=.*' '-allowPUT=.*' '-allowDELETE=.*' \
    >/dev/null
for _ in {1..100}; do
    [[ -S "${PROXY_DIR}/docker.sock" ]] && break
    sleep 0.1
done
if [[ ! -S "${PROXY_DIR}/docker.sock" ]]; then
    echo "!! docker proxy did not start:" >&2
    docker logs "${PROXY_NAME}" >&2 || true
    exit 1
fi

agent_phase "Docker proxy"

# --init runs Docker's built-in tini as the real PID 1 (entrypoint execs
# claude as its child, not PID 1 itself), so orphaned grandchildren -- e.g.
# workers left behind when claude kills a python multiprocessing pool -- get
# reaped instead of turning into zombies. Not exec'd, so the trap above stops
# the docker proxy once the session ends.
STATUS=0
docker run --rm -it \
    --name "${NAME}" \
    --init \
    -e "AGENT_TIMING=${AGENT_TIMING:-0}" \
    --pids-limit "${PIDS_LIMIT}" \
    --memory "${MEMORY_LIMIT}" \
    --dns-search "${DNS_SEARCH}" \
    "${HOST_DOCKER_ARGS[@]}" \
    "${BUILDER_ARGS[@]}" \
    -v "/scratch/tmp/${NAME}:/tmp" \
    -v /scratch:/scratch \
    -v "${PROXY_DIR}:/run/docker-proxy" \
    -v /etc/pip.conf:/etc/pip.conf:ro \
    "${APT_PROXY_MOUNTS[@]}" \
    "${SEED_MOUNT[@]}" \
    "${SETTINGS_MOUNT[@]}" \
    -v "${CREDS}:${CREDS}" \
    -v "${HOME}/.ssh:${HOME}/.ssh:ro" \
    -v "${FLEET_DIR}:/etc/ssh/fleet:ro" \
    -v "${HOME}/.config/gh:${HOME}/.config/gh" \
    -v "${HOME}/.gitconfig:${HOME}/.gitconfig:ro" \
    -w "$(pwd)" \
    "${IMAGE}" "${RUN_ARGS[@]}" || STATUS=$?
set_title "${NAME} (exited)"
exit "${STATUS}"
