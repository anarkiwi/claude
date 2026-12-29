#!/usr/bin/env bash
# Run run.sh and entrypoint.sh in a container with docker and the network
# stubbed, checking the hand-off of agent-guards' fleet/builder.py: its options
# reach the session, an image without it adds nothing, nothing is imported from
# the project directory, and the entrypoint seeds the builder.
# Usage: tools/check-builder.sh
# The quoted heredocs are written out as scripts, so nothing expands here.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "${1:-}" != --inside ]]; then
    exec docker run --rm --network none --tmpfs /scratch:mode=1777,exec -v "${ROOT}:/repo:ro" \
        python:3.12-slim bash /repo/tools/check-builder.sh --inside
fi

STEPS=8
step() { printf '[%d/%d] %s\n' "$1" "${STEPS}" "$2"; }
fail() {
    echo "!! $1" >&2
    cat /tmp/run.log >&2 || true
    exit 1
}

groupadd -g 3001 sw
groupadd -g 998 docker
useradd -m -u 3001 -g sw claude
cat >/usr/local/bin/docker <<'STUB'
#!/usr/local/bin/python3
import os, socket, sys
from pathlib import Path

argv = sys.argv[1:]
image = Path("/tmp/image")
if argv[:2] == ["image", "inspect"]:
    print(image.read_text() if image.exists() else "")
elif argv[0] == "build":
    assert "--pull" in argv
    labels = [a.split("=",1)[1] for a in argv if a.startswith("io.anarkiwi.agent.")]
    with open("/tmp/builds", "a", encoding="utf-8") as log:
        log.write(argv[argv.index("-t")+1] + "\n")
    digest = "sha256:" + labels[0]
    image.write_text(" ".join([digest, *labels]))
    Path(argv[argv.index("--iidfile")+1]).write_text(digest)
elif "cat" in argv:
    if not os.path.exists("/tmp/builder.py"):
        sys.exit("cat: no such file")
    sys.stdout.write(open("/tmp/builder.py", encoding="utf-8").read())
elif argv[:2] == ["run", "-d"]:
    proxy = next(a for a in argv if a.endswith(":/run/proxy")).split(":")[0]
    socket.socket(socket.AF_UNIX).bind(proxy + "/docker.sock")
elif argv[:3] == ["run", "--rm", "-it"]:
    with open("/tmp/session.args", "w", encoding="utf-8") as out:
        out.write("\0".join(argv))
STUB
printf '#!/bin/sh\necho 1.2.3\n' >/usr/local/bin/curl
printf '#!/bin/sh\necho "Mem: 8589934592 8589934592"\n' >/usr/local/bin/free
chmod +x /usr/local/bin/docker /usr/local/bin/curl /usr/local/bin/free
for platform in linux-x64 linux-arm64; do
    install -D -m 0755 /dev/null "/scratch/tmp/claude-dist/${platform}/1.2.3/claude"
done
chmod -R a+rwX /scratch
install -d -m 0777 /tmp/project
echo 'open("/tmp/imported", "w")' >/tmp/project/json.py

session() {
    rm -f /tmp/session.args
    (cd /tmp/project && runuser -u claude -- env HOME=/home/claude "$@" /repo/run.sh) \
        >/tmp/run.log 2>&1 || fail "run.sh $* failed"
    tr '\0' '\n' </tmp/session.args
}
# The options run.sh put on the session, as consecutive lines.
has() { [[ $'\n'"$1"$'\n' == *$'\n'"$2"$'\n'* ]]; }

step 1 "an image without fleet/builder.py adds nothing"
args="$(session)"
if grep -q BUILDER_STUB <<<"${args}" || grep -qi builder /tmp/run.log; then
    fail "a builder appeared from an image without the script"
fi

cat >/tmp/builder.py <<'STUB'
import json
import sys

options = ["-e", "BUILDER_STUB=" + json.dumps(sys.argv[1:]), "-v", "/a b:/a b:ro"]
sys.stdout.write("".join(option + "\0" for option in options))
STUB

step 2 "its options reach the session"
args="$(session)"
has "${args}" $'-e\nBUILDER_STUB=["args"]\n-v\n/a b:/a b:ro' || fail "options missing: ${args}"
[[ ! -e /tmp/imported ]] || fail "the host python imported from the project directory"

step 3 "AGENT_BUILDER names another builder, or none"
has "$(session AGENT_BUILDER=other)" 'BUILDER_STUB=["args", "other"]' || fail "name not passed"
has "$(session AGENT_BUILDER=)" 'BUILDER_STUB=["args", ""]' || fail "empty name not passed"

step 4 "unchanged launches pin the same image ID and build only once"
[[ $(cat /tmp/builds) == claude-code:local-claude ]] || fail "unexpected builds"
has "${args}" "$(cut -d' ' -f1 /tmp/image)" || fail "session did not use image ID"
session AGENT_REBUILD=1 AGENT_TIMING=1 >/dev/null
grep -q 'image: .* ms' /tmp/run.log || fail "missing timing"
session AGENT_REFRESH_HOURS=0 >/dev/null
sed -i 's/ [0-9]*$/ 1/' /tmp/image
session >/dev/null
[[ $(wc -l </tmp/builds) -eq 4 ]] || fail "force or expired rebuild skipped"

step 5 "changes in the client, base and build inputs invalidate reuse"
for platform in linux-x64 linux-arm64; do
    echo changed >"/scratch/tmp/claude-dist/${platform}/1.2.3/claude"
done
session >/dev/null
session BASE_IMAGE=ubuntu:custom >/dev/null
session BASE_IMAGE=ubuntu:custom AGENT_BASE="example@$(cut -d' ' -f1 /tmp/image)" >/dev/null
[[ $(wc -l </tmp/builds) -eq 7 ]] || fail "stale client or base reused"

step 6 "the entrypoint seeds the builder"
install -d /usr/local/lib/agent-guards/fleet
printf '#!/bin/sh\necho "$@" >/tmp/seeded\n' >/usr/local/lib/agent-guards/fleet/builder.py
chmod +x /usr/local/lib/agent-guards/fleet/builder.py
# The rest of the entrypoint needs the built image, so only its start is run.
runuser -u claude -- env HOME=/home/claude timeout 60 /repo/entrypoint.sh >/tmp/run.log 2>&1 || true
[[ "$(cat /tmp/seeded)" == seed ]] || fail "entrypoint.sh did not seed the builder"
step 7 "an offline overlay inherits image packages and accepts local installs"
python3 -m venv /opt/agent-venv
install -d /opt/agent-tools
sed '1c#!/tmp/venv/bin/python' /opt/agent-venv/bin/pip >/opt/agent-tools/pip
chmod +x /opt/agent-tools/pip
overlay_test() {
    runuser -u claude -- bash -euc "source /repo/overlay.sh; $1"
}
overlay_test 'python -c "import pip; assert pip.__file__.startswith(\"/opt/agent-venv/\")"'
overlay_test 'pip install --no-index --ignore-installed /usr/local/lib/python*/ensurepip/_bundled/pip-*.whl'

step 8 "session packages survive restarts and dangling interpreter repairs"
local_import='python -c "import pip; assert pip.__file__.startswith(\"/tmp/venv/\")"'
overlay_test "${local_import}"
ln -sfn /missing /tmp/venv/bin/python3
overlay_test "${local_import}"
rm /tmp/venv/bin/python
overlay_test "${local_import}"
echo ">> launcher checks passed"
