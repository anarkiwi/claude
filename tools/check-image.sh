#!/usr/bin/env bash
# Check a built claude image against this checkout and the agent-guards image
# Dockerfile.claude pins: settings, hooks, directives, tools and a live guard.
# Usage: tools/check-image.sh [IMAGE]   (default claude-code:local-<user>)
# The quoted scripts run in the image, so their expansions are meant literally.
# shellcheck disable=SC2016
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE="${1:-claude-code:local-$(id -un)}"
GUARDS="$(awk '/^FROM .* AS guards$/{print $2}' "${ROOT}/Dockerfile.claude")"
STEPS=9
STEP=0
FAILED=0

step() {
    STEP=$((STEP + 1))
    printf '[%d/%d] %s ... ' "${STEP}" "${STEPS}" "$1"
}

result() {
    if [[ "$1" -eq 0 ]]; then
        echo ok
    else
        echo FAIL
        FAILED=1
    fi
}

in_image() {
    docker run --rm -i --entrypoint bash "${IMAGE}" -c "$1"
}

step "every hook command exists and is executable"
rc=0
in_image 'jq -r ".hooks[][].hooks[].command" /usr/local/share/claude-settings.json |
    while read -r cmd; do [[ -x "${cmd}" ]] || { echo "missing ${cmd}"; exit 1; }; done' || rc=$?
result "${rc}"

step "settings equal settings.json plus the ${GUARDS} hooks"
rc=0
want="$(jq -S . "${ROOT}/settings.json")"
got="$(in_image 'jq -S "del(.hooks)" /usr/local/share/claude-settings.json')"
[[ "${want}" == "${got}" ]] || rc=1
container="$(docker create "${GUARDS}" /none)"
guard_hooks="$(docker cp "${container}:/usr/local/share/agent-guards/claude/hooks.json" - | tar -xO)"
guard_md="$(docker cp "${container}:/usr/local/share/agent-guards/claude/CLAUDE.md" - | tar -xO)"
docker rm "${container}" >/dev/null
got_hooks="$(in_image 'jq -S "{hooks}" /usr/local/share/claude-settings.json')"
[[ "$(jq -S . <<<"${guard_hooks}")" == "${got_hooks}" ]] || rc=1
result "${rc}"

step "global CLAUDE.md is the agent-guards render"
rc=0
[[ "$(in_image 'cat ~/.claude/CLAUDE.md')" == "${guard_md}" ]] || rc=1
result "${rc}"

step "pr-wait and agent-wait run"
rc=0
in_image 'pr-wait --help && agent-wait --help && agent-wait list && /usr/bin/python3 -c "import yaml"' >/dev/null || rc=$?
result "${rc}"

step "fleet/known_hosts.py --help on python3"
rc=0
in_image 'python3 /usr/local/lib/agent-guards/fleet/known_hosts.py --help' >/dev/null || rc=$?
result "${rc}"

step "format_check denies a commit of unformatted Python"
rc=0
out="$(in_image '
    set -e
    repo="$(mktemp -d)"
    git -C "${repo}" init -q
    printf "x  =  1\n" >"${repo}/bad.py"
    git -C "${repo}" add bad.py
    cmd="$(jq -r ".hooks.PreToolUse[] | select(.matcher == \"Bash\") | .hooks[].command" \
        /usr/local/share/claude-settings.json | grep format_check)"
    jq -n --arg cwd "${repo}" \
        "{hook_event_name: \"PreToolUse\", tool_name: \"Bash\", cwd: \$cwd,
          tool_input: {command: \"git commit -m bad\"}}" | "${cmd}"')" || rc=$?
jq -e '.hookSpecificOutput.permissionDecision == "deny"' <<<"${out}" >/dev/null || rc=1
result "${rc}"

step "the system git pre-commit hook rejects an unformatted commit"
rc=0
in_image '
    repo="$(mktemp -d)"
    git -C "${repo}" init -q
    printf "x  =  1\n" >"${repo}/bad.py"
    git -C "${repo}" add bad.py
    ! git -C "${repo}" -c user.name=t -c user.email=t@t commit -qm bad 2>/dev/null' || rc=$?
result "${rc}"

step "claude leaves the terminal title to run.sh"
rc=0
[[ "$(in_image 'printenv CLAUDE_CODE_DISABLE_TERMINAL_TITLE')" == 1 ]] || rc=1
result "${rc}"

step "session Python and device tools work offline"
rc=0
docker run --rm --network none --entrypoint bash "${IMAGE}" -euc '
    source /usr/local/bin/overlay.sh
    [[ ! -w /opt/agent-venv/bin && -w "${VIRTUAL_ENV}/bin" ]]
    command -v aplay v4l2-ctl lsusb
    python -c "import numpy, scipy, sklearn, setuptools, wheel, pylint, pysayme, yaml"
    pip --version && pylint --version' >/dev/null || rc=$?
result "${rc}"

exit "${FAILED}"
