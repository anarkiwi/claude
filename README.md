# claude

Containerized Claude Code, with the shared guard hooks and directives of
[agent-guards](https://github.com/anarkiwi/agent-guards).

## Use

    ./run.sh                 # reuse or build the image and start Remote Control
    ./run.sh <claude args>   # extra args go to claude, e.g. --resume <session-id>

Set `AGENT_TIMING=1` to print startup times and `AGENT_REBUILD=1` to force
a build. See [image reuse](docs/container.md#image-reuse) for the refresh
policy and shared base.

Must be run as the shared `claude` (default) or `ansible` identity; any other
user is rejected. Runs the native `claude` binary as that user, with its
UID/GID, home path, `~/.ssh` and Claude Code credentials, plus `/scratch`,
`~/.config/gh` and `~/.claude` settings bind-mounted in. Docker is reached only
through a socket proxy that refuses any bind mount from `/home`, `/root`,
`/proc` or the docker socket, so containers a session starts cannot write the
identity's home. `AGENT_SYNOLOGY=1` mounts the [NAS ansible
tree](docs/container.md#nas-ansible-tree) for the `ansible` identity. Each identity on each host keeps its **own** login — sharing
one across containers invalidates it, see
[docs/container.md](docs/container.md#credentials). Credentials are the only
read-write host state; config is read-only, and session state (conversations,
history, memories) is discarded on exit. The container's `/tmp` is host-backed
at `/scratch/tmp/<name>` (named `claude-<host>-<dir>`) for live inspection, and
emptied at startup apart from the venv in it. Permission mode defaults to
`auto` from the image `settings.json`, which wins over the host's, and
agent-guards' directives are installed as the container's global `CLAUDE.md`. The
`claude` binary is fetched into a version-keyed cache under
`/scratch/tmp/claude-dist`, shared by every host, so a release is downloaded
once for the fleet. Host-specific extras (`--privileged`, `--gpus`, a CUDA
base image) are opt-in via `hosts/<hostname>.sh`. ssh trusts only a read-only
known_hosts of GitHub and the ansible inventory's ssh hosts, with a matching
ssh_config, both rebuilt by agent-guards' `fleet/known_hosts.py` on every run, so
`ssh <host>` works without prompts.
See [docs/container.md](docs/container.md).

## Hooks, tools and directives

The PreToolUse and SessionStart guards, `agent-wait`, `pr-wait`, `fleet/known_hosts.py` and
the global `CLAUDE.md` come from the pinned
`ghcr.io/anarkiwi/agent-guards` image named in `Dockerfile.claude`; dependabot
bumps it. Edit the directives in agent-guards'
[`directives/AGENTS.md.j2`](https://github.com/anarkiwi/agent-guards/blob/main/directives/AGENTS.md.j2) and the
guards in its [`guards/`](https://github.com/anarkiwi/agent-guards/tree/main/guards); see its
[README](https://github.com/anarkiwi/agent-guards#readme). `waitpid` (util-linux-extra) and `tail --pid` wait on a
process.
