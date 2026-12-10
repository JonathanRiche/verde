#!/usr/bin/env python3
"""Download Zig package dependencies with curl so builds survive networks that
Zig's own HTTP client cannot use.

Zig 0.17.1 looks for `<global cache>/p/<hash>.tar.gz` before it goes to the
network, and it always checks the unpacked tree against the `.hash` in the
manifest. This script downloads the archive named by `.url` (curl, HTTPS only,
system CA store, IPv6 -> IPv4 fallback, retries) and places it there. It does
not compute or trust any hash itself: an archive that does not match is
rejected by Zig's hash check.

Commands:
  prefetch PKG_DIR...       Walk each package's eager dependency tree and
                            download any package that is neither unpacked in
                            PKG_DIR/zig-pkg nor in the global cache.
  from-log LOG PKG_DIR...   Download the dependencies named by Zig fetch
                            errors (`build.zig.zon:L:C: error: ...`) in LOG.
                            Exits 3 when LOG has no fetch error to act on.

Both print `fetched=N` on the last line.
"""

from __future__ import annotations

import gzip
import lzma
import bz2
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from dataclasses import dataclass
from pathlib import Path

HASH_RE = re.compile(r"^[A-Za-z0-9_.\-]{1,200}$")
ZON_ERROR_RE = re.compile(r"^(?P<file>\S*build\.zig\.zon):(?P<line>\d+):(?P<col>\d+): error: (?P<msg>.*)$")
INTEGRITY_ERROR_RE = re.compile(r"hash mismatch|invalid hash|missing hash", re.IGNORECASE)


def log(message: str) -> None:
    print(f"fetch-zig-deps: {message}", file=sys.stderr, flush=True)


class FetchError(Exception):
    pass


# ---------------------------------------------------------------------------
# build.zig.zon parsing (only what dependency discovery needs)


@dataclass
class Dep:
    name: str
    url: str | None
    hash: str | None
    path: str | None
    lazy: bool
    first_line: int
    last_line: int


def _skip_string(text: str, i: int) -> int:
    """i points at an opening quote; return the index after the closing one."""
    i += 1
    while i < len(text):
        c = text[i]
        if c == "\\":
            i += 2
            continue
        if c == '"':
            return i + 1
        if c == "\n":
            return i
        i += 1
    return i


def _blank_comments(text: str) -> str:
    """Replace // comments with spaces so offsets and line numbers survive."""
    out = []
    i = 0
    while i < len(text):
        c = text[i]
        if c == '"':
            j = _skip_string(text, i)
            out.append(text[i:j])
            i = j
        elif c == "\\" and text.startswith("\\\\", i):
            j = text.find("\n", i)
            j = len(text) if j < 0 else j
            out.append(text[i:j])
            i = j
        elif text.startswith("//", i):
            j = text.find("\n", i)
            j = len(text) if j < 0 else j
            out.append(" " * (j - i))
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


def _match_brace(text: str, open_idx: int) -> int:
    depth = 0
    i = open_idx
    while i < len(text):
        c = text[i]
        if c == '"':
            i = _skip_string(text, i)
            continue
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    raise FetchError("unbalanced braces in build.zig.zon")


_ENTRY_RE = re.compile(r'\.(@"(?:[^"\\]|\\.)*"|[A-Za-z_][A-Za-z0-9_]*)\s*=\s*\.\{')
_FIELD_RE = re.compile(r'\.(url|hash|path)\s*=\s*"((?:[^"\\]|\\.)*)"')
_LAZY_RE = re.compile(r"\.lazy\s*=\s*(true|false)")


def parse_deps(raw: str) -> list[Dep]:
    text = _blank_comments(raw)
    m = re.search(r"\.dependencies\s*=\s*\.\{", text)
    if not m:
        return []
    start = m.end() - 1
    end = _match_brace(text, start)
    deps: list[Dep] = []
    i = start + 1
    while True:
        em = _ENTRY_RE.search(text, i, end)
        if not em:
            break
        body_start = em.end() - 1
        body_end = _match_brace(text, body_start)
        body = text[body_start : body_end + 1]
        fields = {k: v for k, v in _FIELD_RE.findall(body)}
        lazy = _LAZY_RE.search(body)
        deps.append(
            Dep(
                name=em.group(1),
                url=fields.get("url"),
                hash=fields.get("hash"),
                path=fields.get("path"),
                lazy=bool(lazy and lazy.group(1) == "true"),
                first_line=text.count("\n", 0, em.start()) + 1,
                last_line=text.count("\n", 0, body_end) + 1,
            )
        )
        i = body_end + 1
    return deps


# ---------------------------------------------------------------------------
# Package file access (unpacked directory or cached tarball)


class DirFiles:
    def __init__(self, root: Path):
        self.root = root
        self.key = f"dir:{root}"

    def read(self, rel: str) -> str | None:
        try:
            return (self.root / rel).read_text(encoding="utf-8")
        except (FileNotFoundError, NotADirectoryError):
            return None


class TarFiles:
    """Manifests inside a cached .tar.gz, with a single top-level directory
    stripped the same way Zig does when it unpacks."""

    def __init__(self, path: Path):
        self.key = f"tar:{path}"
        self.manifests: dict[str, str] = {}
        names: list[str] = []
        raw: dict[str, bytes] = {}
        with tarfile.open(path, "r:gz") as tar:
            for member in tar:
                name = member.name[2:] if member.name.startswith("./") else member.name
                names.append(name)
                if member.isfile() and (name == "build.zig.zon" or name.endswith("/build.zig.zon")):
                    f = tar.extractfile(member)
                    if f is not None:
                        raw[name] = f.read()
        tops = {n.split("/", 1)[0] for n in names if n}
        strip = len(tops) == 1 and all("/" in n or n in tops for n in names if n)
        prefix = (next(iter(tops)) + "/") if strip else ""
        for name, data in raw.items():
            rel = name[len(prefix) :] if prefix and name.startswith(prefix) else name
            self.manifests[os.path.normpath(rel)] = data.decode("utf-8", "replace")

    def read(self, rel: str) -> str | None:
        return self.manifests.get(os.path.normpath(rel))


# ---------------------------------------------------------------------------
# Downloading


def zig_global_cache_dir() -> Path:
    env = os.environ.get("ZIG_GLOBAL_CACHE_DIR")
    if env:
        return Path(env)
    try:
        out = subprocess.run(["zig", "env"], check=True, capture_output=True, text=True).stdout
    except (OSError, subprocess.CalledProcessError) as err:
        raise FetchError(f"`zig env` failed ({err}); is zig on PATH (run `mise install`)?")
    m = re.search(r'\.global_cache_dir\s*=\s*"((?:[^"\\]|\\.)*)"', out) or re.search(
        r'"global_cache_dir"\s*:\s*"((?:[^"\\]|\\.)*)"', out
    )
    if not m:
        raise FetchError("could not find global_cache_dir in `zig env` output")
    return Path(m.group(1).encode().decode("unicode_escape"))


def _require(tool: str, why: str) -> str:
    path = shutil.which(tool)
    if not path:
        raise FetchError(f"`{tool}` is required to {why}; install it with your package manager")
    return path


def _curl(url: str, dest: Path) -> None:
    curl = _require("curl", "download Zig dependencies")
    cmd = [
        curl,
        "--fail",
        "--location",
        "--proto", "=https",
        "--proto-redir", "=https",
        "--tlsv1.2",
        "--connect-timeout", "20",
        "--max-time", "900",
        "--retry", "5",
        "--retry-all-errors",
        "--retry-delay", "2",
        "--silent",
        "--show-error",
        "--output", str(dest),
        url,
    ]
    result = subprocess.run(cmd, capture_output=True, text=True)
    if result.returncode != 0:
        raise FetchError(f"curl failed for {url}: {result.stderr.strip() or f'exit {result.returncode}'}")


def _git_archive(url: str, dest_tar: Path, work: Path) -> None:
    git = _require("git", "fetch git+https Zig dependencies")
    remote, _, ref = url[len("git+"):].partition("#")
    if not ref:
        raise FetchError(f"{url}: git dependency without a #commit cannot be fetched reproducibly")
    repo = work / "repo"
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0")

    def run(*args: str) -> None:
        r = subprocess.run([git, *args], capture_output=True, text=True, env=env)
        if r.returncode != 0:
            raise FetchError(f"git {' '.join(args[:3])} failed for {url}: {r.stderr.strip()}")

    run("init", "--quiet", str(repo))
    run("-C", str(repo), "fetch", "--quiet", "--depth", "1", remote, ref)
    with dest_tar.open("wb") as out:
        r = subprocess.run(
            [git, "-C", str(repo), "archive", "--format=tar", "--prefix=pkg/", "FETCH_HEAD"],
            stdout=out, stderr=subprocess.PIPE, text=False, env=env,
        )
    if r.returncode != 0:
        raise FetchError(f"git archive failed for {url}: {r.stderr.decode(errors='replace').strip()}")


def _to_tar_gz(src: Path, dest: Path, url: str) -> None:
    """Zig reads the cache entry as .tar.gz; convert other archive formats.
    Zig hashes the unpacked files, so recompressing does not change the hash."""
    with src.open("rb") as f:
        head = f.read(512)
    if head[:2] == b"\x1f\x8b":
        shutil.copyfile(src, dest)
        return
    if head[:4] == b"\x28\xb5\x2f\xfd":
        zstd = _require("zstd", f"unpack {url}")
        with dest.open("wb") as raw_out, gzip.GzipFile(fileobj=raw_out, mode="wb", mtime=0) as gz:
            proc = subprocess.Popen([zstd, "-dc", str(src)], stdout=subprocess.PIPE)
            assert proc.stdout is not None
            shutil.copyfileobj(proc.stdout, gz)
            if proc.wait() != 0:
                raise FetchError(f"zstd could not decompress {url}")
        return
    opener = None
    if head[:6] == b"\xfd7zXZ\x00":
        opener = lzma.open
    elif head[:3] == b"BZh":
        opener = bz2.open
    elif head[257:262] == b"ustar":
        opener = open
    if opener is None:
        raise FetchError(f"{url}: unsupported archive format (Zig's cache only takes tar archives)")
    with opener(src, "rb") as inp, dest.open("wb") as raw_out, gzip.GzipFile(fileobj=raw_out, mode="wb", mtime=0) as gz:
        shutil.copyfileobj(inp, gz)


class Fetcher:
    def __init__(self, cache_dir: Path):
        self.cache_dir = cache_dir
        self.fetched: list[str] = []

    def cached_path(self, pkg_hash: str) -> Path:
        if not HASH_RE.match(pkg_hash):
            raise FetchError(f"refusing unexpected package hash {pkg_hash!r}")
        return self.cache_dir / "p" / f"{pkg_hash}.tar.gz"

    def fetch(self, dep: Dep) -> Path:
        assert dep.url and dep.hash
        dest = self.cached_path(dep.hash)
        if dest.exists():
            return dest
        (self.cache_dir / "p").mkdir(parents=True, exist_ok=True)
        tmp_root = self.cache_dir / "tmp"
        tmp_root.mkdir(parents=True, exist_ok=True)
        work = Path(tempfile.mkdtemp(prefix="verde-fetch-", dir=tmp_root))
        try:
            raw = work / "download"
            if dep.url.startswith("git+https://"):
                _git_archive(dep.url, raw, work)
            elif dep.url.startswith("https://"):
                _curl(dep.url, raw)
            else:
                raise FetchError(f"{dep.url}: only https:// and git+https:// dependencies are supported")
            staged = work / "staged.tar.gz"
            _to_tar_gz(raw, staged, dep.url)
            try:
                with tarfile.open(staged, "r:gz") as tar:
                    tar.getmembers()
            except (tarfile.TarError, OSError, EOFError) as err:
                raise FetchError(f"{dep.url}: download is not a readable tar archive ({err})")
            os.replace(staged, dest)
        finally:
            shutil.rmtree(work, ignore_errors=True)
        size_mb = dest.stat().st_size / 1_000_000
        log(f"downloaded {dep.hash} ({size_mb:.1f} MB) from {dep.url}")
        self.fetched.append(dep.hash)
        return dest


# ---------------------------------------------------------------------------
# Commands


def _package_files(pkg_dirs: list[Path], fetcher: Fetcher, pkg_hash: str):
    for pkg_dir in pkg_dirs:
        unpacked = pkg_dir / "zig-pkg" / pkg_hash
        if unpacked.is_dir():
            return DirFiles(unpacked)
    cached = fetcher.cached_path(pkg_hash)
    if cached.exists():
        try:
            return TarFiles(cached)
        except (tarfile.TarError, OSError, EOFError):
            return None
    return None


def prefetch(pkg_dirs: list[Path], fetcher: Fetcher) -> None:
    seen_pkgs: set[str] = set()
    seen_manifests: set[tuple[str, str]] = set()

    def walk(files, rel_dir: str, in_repo: bool) -> None:
        key = (files.key, os.path.normpath(rel_dir))
        if key in seen_manifests:
            return
        seen_manifests.add(key)
        text = files.read(os.path.join(rel_dir, "build.zig.zon"))
        if text is None:
            return
        for dep in parse_deps(text):
            if dep.path is not None:
                sub = os.path.normpath(os.path.join(rel_dir, dep.path))
                if sub.startswith("..") and not in_repo:
                    continue
                walk(files, sub, in_repo)
                continue
            if not dep.url or not dep.hash or dep.lazy:
                # Lazy dependencies are resolved by `from-log` after Zig's
                # configure step says which ones the build actually needs.
                continue
            if dep.hash in seen_pkgs:
                continue
            seen_pkgs.add(dep.hash)
            pkg_files = _package_files(pkg_dirs, fetcher, dep.hash)
            if pkg_files is None:
                fetcher.fetch(dep)
                pkg_files = _package_files(pkg_dirs, fetcher, dep.hash)
            if pkg_files is not None:
                walk(pkg_files, ".", False)

    for pkg_dir in pkg_dirs:
        walk(DirFiles(pkg_dir), ".", True)


def from_log(log_path: Path, pkg_dirs: list[Path], fetcher: Fetcher) -> int:
    integrity_errors: list[str] = []
    actionable = 0
    seen: set[str] = set()
    for line in log_path.read_text(encoding="utf-8", errors="replace").splitlines():
        m = ZON_ERROR_RE.match(line.strip())
        if not m:
            continue
        zon = Path(m.group("file"))
        candidates = [zon] if zon.is_absolute() else [d / zon for d in pkg_dirs] + [Path.cwd() / zon]
        zon_path = next((c for c in candidates if c.is_file()), None)
        if zon_path is None:
            continue
        line_no = int(m.group("line"))
        dep = next(
            (d for d in parse_deps(zon_path.read_text(encoding="utf-8")) if d.first_line <= line_no <= d.last_line),
            None,
        )
        if dep is None or not dep.url or not dep.hash:
            continue
        if INTEGRITY_ERROR_RE.search(m.group("msg")):
            integrity_errors.append(f"{dep.hash}: {m.group('msg')} ({fetcher.cached_path(dep.hash)})")
            continue
        if dep.hash in seen:
            continue
        seen.add(dep.hash)
        actionable += 1
        if fetcher.cached_path(dep.hash).exists():
            # Zig already had the archive and still failed; downloading again
            # would not help.
            integrity_errors.append(f"{dep.hash}: {m.group('msg')} even though {fetcher.cached_path(dep.hash)} exists")
            continue
        fetcher.fetch(dep)
    if integrity_errors:
        for e in integrity_errors:
            log(f"integrity check failed: {e}")
        log("move the named archive out of the Zig cache and re-run; never edit the hash to match")
        raise FetchError("Zig rejected a cached dependency archive")
    return 0 if actionable else 3


def main(argv: list[str]) -> int:
    if len(argv) < 2 or argv[1] not in ("prefetch", "from-log"):
        print(__doc__, file=sys.stderr)
        return 2
    try:
        fetcher = Fetcher(zig_global_cache_dir())
        if argv[1] == "prefetch":
            pkg_dirs = [Path(p).resolve() for p in argv[2:]]
            prefetch(pkg_dirs, fetcher)
            rc = 0
        else:
            if len(argv) < 4:
                print(__doc__, file=sys.stderr)
                return 2
            pkg_dirs = [Path(p).resolve() for p in argv[3:]]
            rc = from_log(Path(argv[2]), pkg_dirs, fetcher)
    except FetchError as err:
        log(f"error: {err}")
        print(f"fetched={len(fetcher.fetched) if 'fetcher' in locals() else 0}")
        return 1
    print(f"fetched={len(fetcher.fetched)}")
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
