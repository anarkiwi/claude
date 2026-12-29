#!/usr/bin/env bash
# Seed the top-level Claude config from the host so the client recognises the
# existing authenticated install (onboarding state, OAuth account) instead of
# treating the container as a new installation. The seed is bind-mounted
# read-only; we copy it to a writable in-container path so session writes stay
# ephemeral and never touch the host file.
set -euo pipefail
started=${EPOCHREALTIME/./}

# claude is exec'd directly rather than from a login shell, so the image's
# profile.d umask never runs: set it here for the session and everything it
# spawns, so writes stay group-writable for the shared "sw" group.
umask 002

# The builder run.sh passed in, written where buildx reads it.
BUILDER=/usr/local/lib/agent-guards/fleet/builder.py
if [[ -x "${BUILDER}" ]]; then
    "${BUILDER}" seed
fi

SEED="${HOME}/.claude.json.seed"
DEST="${HOME}/.claude.json"

# Overwrite any config baked in at build time (install.sh writes a fresh
# ~/.claude.json) so the host's onboarding/account state always wins.
if [[ -f "${SEED}" ]]; then
    cp "${SEED}" "${DEST}"
fi

# Seed the writable settings.json from the host (or {} if absent), then overlay
# the image's canonical settings, which win: that is what enables auto
# permission mode and the hooks without depending on host settings. The allow
# list and every event's hook list are unioned rather than replaced, so host
# entries survive, deduped so re-runs stay idempotent.
SETTINGS_SEED="${HOME}/.claude/settings.json.seed"
SETTINGS="${HOME}/.claude/settings.json"
IMAGE_SETTINGS="/usr/local/share/claude-settings.json"
BASE='{}'
if [[ -f "${SETTINGS_SEED}" ]] && jq -e . "${SETTINGS_SEED}" >/dev/null 2>&1; then
    BASE="$(cat "${SETTINGS_SEED}")"
fi
printf '%s' "${BASE}" | jq --slurpfile s "${IMAGE_SETTINGS}" '
    def union($a; $b): (($a // []) + ($b // [])) | unique_by(tojson);
    . as $host | ($host * $s[0])
    | .hooks = reduce (($host.hooks // {}) + ($s[0].hooks // {}) | keys[]) as $e
        (.hooks // {}; .[$e] = union($host.hooks[$e]; $s[0].hooks[$e]))
    | .permissions.allow = union($host.permissions.allow; $s[0].permissions.allow)
' > "${SETTINGS}"

# Auto-memory lives in the container's private /dev/shm tmpfs (the image
# settings.json points autoMemoryDirectory there), so it dies with the
# container. Wipe it, and any memory under the default per-project path, before
# the client starts, so no session ever reads another's memories.
MEMORY_DIR="$(jq -r '.autoMemoryDirectory' "${SETTINGS}")"
rm -rf "${MEMORY_DIR}" "${HOME}"/.claude/projects/*/memory
install -d -m 0700 "${MEMORY_DIR}"

# /tmp is a host mount so the client's working files are visible from outside
# (see run.sh), which would otherwise carry a session's scratch into the next
# one: empty it here instead, so only the live session's state is ever present.
# mindepth 1 keeps the mount point itself; the venv below is the one thing in
# there meant to outlive a session, so it is excluded; sudo covers root-owned
# leftovers that would fail under
# set -e.
sudo find /tmp -mindepth 1 -maxdepth 1 ! -name venv -exec rm -rf {} +

# shellcheck disable=SC1091
source /usr/local/bin/overlay.sh

# The tty entry is a glob: the CDC node's index follows enumeration order, so a
# device that was replugged (or that shares the host with another CDC gadget)
# comes back as ttyACM1 and up. A glob that matches nothing stays literal and
# is skipped by the -e test. The test is inside an if rather than trailing a
# && so a final non-existent entry cannot make the loop -- and, under set -e,
# this script -- exit non-zero on a host with none of these devices attached.
for dev in /dev/snd /dev/video0 /dev/ttyACM* /dev/bus/usb; do
    if [[ -e "${dev}" ]]; then
        sudo chmod -R a+rw "${dev}"
    fi
done

if [[ ${AGENT_TIMING:-0} == 1 ]]; then
    printf '>> entrypoint: %d ms\n' "$(((${EPOCHREALTIME/./} - started) / 1000))" >&2
fi
exec claude "$@"
