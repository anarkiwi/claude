"""run.sh gives the NAS ansible tree to the ansible identity only."""

import pathlib
import re
import subprocess

import pytest

LAUNCHER = (pathlib.Path(__file__).resolve().parent.parent / "run.sh").read_text(encoding="utf-8")
TREE = "/synology/ansible"


def fragment(pattern):
    match = re.search(pattern, LAUNCHER, re.MULTILINE | re.DOTALL)
    assert match, pattern
    return match.group(0)


def bash(script):
    return subprocess.run(
        ["bash", "-euo", "pipefail", "-c", script],
        capture_output=True,
        text=True,
        check=False,
    )


@pytest.mark.parametrize("user", ["ansible", "claude"])
@pytest.mark.parametrize("enabled", [None, "0", "1"])
@pytest.mark.parametrize("present", [False, True])
def test_mount(tmp_path, user, enabled, present):
    tree = tmp_path / "ansible"
    if present:
        tree.mkdir()
        (tree / ".ansible_vault_finf").touch()
    block = fragment(r"^if \[\[ \$\{AGENT_SYNOLOGY.*?^fi$").replace(TREE, str(tree))
    setting = "" if enabled is None else f"AGENT_SYNOLOGY={enabled}\n"
    result = bash(
        f"CONTAINER_USER={user}\nHOST_DOCKER_ARGS=()\n{setting}{block}\n"
        'echo "${HOST_DOCKER_ARGS[*]}"'
    )
    wanted = user == "ansible" and enabled == "1"
    assert result.returncode == int(wanted and not present), result.stderr
    if result.returncode:
        assert "AGENT_SYNOLOGY=0" in result.stderr
    else:
        assert result.stdout.strip() == (f"-v {tree}:{tree}" if wanted else "")
    assert tree.exists() == present


@pytest.mark.parametrize("user", ["ansible", "claude"])
@pytest.mark.parametrize("present", [False, True])
def test_proxy_allowlist(tmp_path, user, present):
    nas = tmp_path / "synology"
    tree = nas / "ansible"
    (nas / "audio").mkdir(parents=True)
    if present:
        tree.mkdir()
    deny = fragment(r"^DENY=\(.*?\n\[\[ [^\n]*$").replace(TREE, str(tree))
    result = bash(
        f"CONTAINER_USER={user}\n{deny}\n{fragment(r'^bind_allow\(\) \{.*?^\}$')}\n"
        f"bind_allow {tmp_path}"
    )
    assert result.returncode == 0, result.stderr
    allowed = set(result.stdout.split())
    if user == "ansible" or not present:
        assert str(nas) in allowed or allowed == {str(nas / "audio")}
    if user == "claude":
        assert allowed == {str(nas / "audio")}
    else:
        assert allowed == {str(nas)}
