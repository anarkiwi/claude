# claude

Containerized Claude Code and its PreToolUse guard hooks.

## Use

    ./run.sh                 # build image, start an interactive Remote Control session
    ./run.sh <claude args>   # extra args go to claude, e.g. --resume <session-id>

Must be run as the shared `claude` (default) or `ansible` identity; any other
user is rejected. Runs the native `claude` binary as that user, with its
UID/GID, home path, `~/.ssh` and Claude Code credentials, plus `/scratch`,
`~/.config/gh` and `~/.claude` settings bind-mounted in. Docker is reached only
through a socket proxy that refuses any bind mount from `/home`, `/root`,
`/proc` or the docker socket, so containers a session starts cannot write the
identity's home. Each identity on each host keeps its **own** login — sharing
one across containers invalidates it, see
[docs/container.md](docs/container.md#credentials). Credentials are the only
read-write host state; config is read-only, and session state (conversations,
history, memories) is discarded on exit. The container's `/tmp` is host-backed
at `/scratch/tmp/<name>` (named `claude-<host>-<dir>`) for live inspection, and
emptied at startup apart from the venv in it. Permission mode defaults to
`auto` from the image `settings.json`, which wins over the host's, and this
repo's `CLAUDE.md` is installed as the container's global one. The
`claude` binary is fetched into a version-keyed cache under
`/scratch/tmp/claude-dist`, shared by every host, so a release is downloaded
once for the fleet. Host-specific extras (`--privileged`, `--gpus`, a CUDA
base image) are opt-in via `hosts/<hostname>.sh`. ssh trusts only a read-only
known_hosts of GitHub and the ansible inventory's ssh hosts, with a matching
ssh_config, both rebuilt by `fleet/known_hosts.py` on every run, so
`ssh <host>` works without prompts.
See [docs/container.md](docs/container.md).

## Hooks

`hooks/` holds PreToolUse guards wired into `settings.json` and installed into
the image by the `Dockerfile.claude`. Each denies a tool call that would violate
a coding directive; run their tests with `cd hooks && pytest -n auto`.

| Hook | Blocks |
| --- | --- |
| `min_comments.py` | Python docstring descriptions over 3 lines (PEP 257, sections excluded), or consecutive comment lines |
| `format_check.py` | `git commit` whose content fails `black` (Python) or `clang-format` (C/C++) |
| `durable_comments.py` | `git commit` whose comments carry a measurement, a percentage, a date, or the story of an earlier version |
| `worktree_guard.py` | a git worktree outside the repo it belongs to |
| `docker_mount_guard.py` | `docker run -v` with a missing source under `/scratch` |
| `wait_guard.py` | wait loops that can hang: `pgrep -f`/`ps` or `gh` polled in a loop, `gh pr checks --watch`, sleeping loops with no `timeout`, `inotifywait` on NFS |

See [docs/hooks.md](docs/hooks.md).

## Tools

`pr-wait <PR> [--merge]` waits for a PR's checks and mergeability, optionally
merges it, and exits with a code naming the outcome (conflict, failed checks,
blocked, ...). `waitpid` (util-linux-extra) and `tail --pid` wait on a process.
See [docs/tools.md](docs/tools.md).
