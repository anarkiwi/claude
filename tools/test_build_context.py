"""Every local COPY source in Dockerfile.claude must survive the .dockerignore allowlist."""

import fnmatch
import pathlib
import re
import shlex

ROOT = pathlib.Path(__file__).resolve().parent.parent


def copy_sources(dockerfile):
    text = re.sub(r"\\\n", " ", dockerfile.read_text(encoding="utf-8"))
    for line in text.splitlines():
        words = line.split()
        if not words or words[0].upper() != "COPY":
            continue
        args = [w for w in words[1:] if not w.startswith("--")]
        if any(w.startswith("--from") for w in words[1:]):
            continue
        yield from args[:-1]


def included(path, patterns):
    keep = True
    for pattern in patterns:
        negate = pattern.startswith("!")
        if fnmatch.fnmatchcase(path, pattern.lstrip("!")):
            keep = negate
    return keep


def ignore_patterns(dockerignore):
    lines = dockerignore.read_text(encoding="utf-8").splitlines()
    return [ln.strip() for ln in lines if ln.strip() and not ln.lstrip().startswith("#")]


def test_included_last_match_wins():
    patterns = ["*", "!conf/*.json", "conf/secret.json"]
    assert included("conf/a.json", patterns)
    assert not included("conf/secret.json", patterns)
    assert not included("run.sh", patterns)


def test_copy_sources_skips_other_stages(tmp_path):
    dockerfile = tmp_path / "Dockerfile"
    dockerfile.write_text(
        "FROM x\nCOPY --from=dist --chmod=0755 \\\n    a /b\nCOPY --chmod=0644 c d /e/\n",
        encoding="utf-8",
    )
    assert list(copy_sources(dockerfile)) == ["c", "d"]


def test_every_copy_source_reaches_build_context():
    patterns = ignore_patterns(ROOT / ".dockerignore")
    sources = list(copy_sources(ROOT / "Dockerfile.claude"))
    assert sources
    missing = [s for s in sources if not included(s, patterns)]
    assert not missing, f"add to .dockerignore: {missing}"
    for source in sources:
        assert (ROOT / source).is_file(), source


def test_image_reuse_tracks_every_local_copy():
    launcher = (ROOT / "run.sh").read_text(encoding="utf-8")
    image_files = re.search(r"^IMAGE_FILES=\(([^)]*)\)", launcher, re.MULTILINE)
    assert image_files
    inputs = set(shlex.split(image_files.group(1)))
    assert inputs == {".dockerignore", *copy_sources(ROOT / "Dockerfile.claude")}
