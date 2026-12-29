#!/usr/bin/env bash
# Sourced by the entrypoint. Keep existing packages when repairing interpreter links.
VENV=/tmp/venv
if [[ ! -f "${VENV}/bin/activate" || ! -f "${VENV}/pyvenv.cfg" ||
    ! "${VENV}/bin/python" -ef /opt/agent-venv/bin/python ||
    ! "${VENV}/bin/python3" -ef /opt/agent-venv/bin/python ]]; then
    rm -f "${VENV}/bin/python" "${VENV}/bin/python3" "${VENV}"/bin/python3.[0-9][0-9]
    python3 -I -m venv --without-pip "${VENV}"
fi
# Load image packages after the session's site-packages, including .pth files.
for base in /opt/agent-venv/lib/python*/site-packages; do
    overlay="${VENV}/${base#/opt/agent-venv/}"
    mkdir -p "${overlay}"
    printf "import site; site.addsitedir('%s')\n" "${base}" >"${overlay}/agent-base.pth"
done
export PATH="/opt/agent-tools:${PATH}"
# shellcheck disable=SC1091
source "${VENV}/bin/activate"
