"""Cargo-style content-addressed artifact store shared by mpR plugins.

Standard library only. Every model weight or config file is verified against its pinned
SHA-256 (or git blob SHA-1) and cached under PLUGIN_BLOB_STORE/blobs/<sha256>. Placing
into a plugin's data/ directory uses APFS clone (`cp -c`) or hard-link so multiple
plugin versions or installs share the same on-disk blocks with zero duplication.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import urllib.error
import urllib.request
from typing import Iterable

from plugin_rpc import JOB_FAILED, Job, PluginError


def blob_store_dir(data_dir: Path) -> Path:
    """Resolve the shared content-addressed blob cache directory."""
    env = os.environ.get("PLUGIN_BLOB_STORE", "").strip()
    if env:
        return Path(env)
    return data_dir.parent.parent / "_store" / "blobs"


def sha256_file(path: Path, job: Job | None = None) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(8 * 1024 * 1024), b""):
            if job is not None:
                job.check()
            digest.update(block)
    return digest.hexdigest()


def git_blob_sha(body: bytes) -> str:
    return hashlib.sha1(b"blob " + str(len(body)).encode() + b"\0" + body).hexdigest()


def file_fingerprint(path: Path) -> dict[str, int] | None:
    try:
        st = path.stat()
    except OSError:
        return None
    return {"size": st.st_size, "mtime_ns": st.st_mtime_ns}


def verify_marker(data_dir: Path, files: Iterable[str], marker_name: str = "verified.json") -> list[str]:
    """Return names of files missing or modified since `write_marker` ran."""
    try:
        recorded = json.loads((data_dir / marker_name).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        recorded = {}
    missing: list[str] = []
    for name in files:
        fp = file_fingerprint(data_dir / name)
        if fp is None or recorded.get(name) != fp:
            missing.append(name)
    return missing


def write_marker(data_dir: Path, files: Iterable[str], marker_name: str = "verified.json") -> None:
    data_dir.mkdir(parents=True, exist_ok=True)
    marker = {name: file_fingerprint(data_dir / name) for name in files}
    tmp = data_dir / f".{marker_name}.part"
    tmp.write_text(json.dumps(marker, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.replace(tmp, data_dir / marker_name)


def place_file(source: Path, target: Path) -> None:
    """Materialize `source` at `target` via APFS clone, hard-link, or copy, atomically."""
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_name(f".{target.name}.part")
    tmp.unlink(missing_ok=True)
    placed = False
    if shutil.which("cp"):
        res = subprocess.run(["/bin/cp", "-c", str(source), str(tmp)], capture_output=True, check=False)
        placed = res.returncode == 0
    if not placed:
        try:
            os.link(source, tmp)
            placed = True
        except OSError:
            pass
    if not placed:
        shutil.copyfile(source, tmp)
    os.replace(tmp, target)


def _matches(path: Path, *, size: int | None, sha256: str | None, git_sha: str | None, job: Job | None) -> bool:
    if not path.is_file():
        return False
    if size is not None and path.stat().st_size != size:
        return False
    if sha256 is not None:
        return sha256_file(path, job) == sha256
    if git_sha is not None:
        return git_blob_sha(path.read_bytes()) == git_sha
    return True


def _download_resumable(
    url: str,
    target: Path,
    *,
    size: int | None,
    sha256: str | None,
    git_sha: str | None,
    job: Job | None,
    user_agent: str,
) -> Path:
    partial = target.with_name(f".{target.name}.part")
    have = partial.stat().st_size if partial.is_file() else 0
    if size is not None and have > size:
        partial.unlink()
        have = 0
    headers = {"User-Agent": user_agent}
    if have > 0:
        headers["Range"] = f"bytes={have}-"
    try:
        req = urllib.request.Request(url, headers=headers)
        with urllib.request.urlopen(req, timeout=60) as response:
            if have > 0 and getattr(response, "status", 200) != 206:
                have = 0
            total = size
            if total is None:
                cl = response.headers.get("Content-Length")
                if cl and cl.isdigit():
                    total = have + int(cl)
            with partial.open("ab" if have else "wb") as output:
                done = have
                while block := response.read(4 * 1024 * 1024):
                    if job is not None:
                        job.check()
                    output.write(block)
                    done += len(block)
                    if job is not None:
                        frac = min(done / total, 1.0) if total and total > 0 else None
                        job.progress(f"download {target.name}", frac)
    except (OSError, urllib.error.URLError) as error:
        raise PluginError(JOB_FAILED, f"Download failed for {target.name}: {error}") from error

    if not _matches(partial, size=size, sha256=sha256, git_sha=git_sha, job=job):
        partial.unlink(missing_ok=True)
        raise PluginError(JOB_FAILED, f"Verification failed for {target.name}")
    return partial


def ensure_artifact(
    url: str,
    target: Path,
    *,
    data_dir: Path,
    size: int | None = None,
    sha256: str | None = None,
    git_sha: str | None = None,
    search_paths: Iterable[Path] = (),
    job: Job | None = None,
    user_agent: str = "mpr-plugin/1",
) -> Path:
    """Ensure `target` exists and matches its pinned digest, reusing blob cache or local installs."""
    if job is not None:
        job.progress(f"verify {target.name}", None)
    if _matches(target, size=size, sha256=sha256, git_sha=git_sha, job=job):
        return target

    blobs = blob_store_dir(data_dir)
    blob_path = (blobs / sha256) if sha256 else None
    if blob_path is not None and _matches(blob_path, size=size, sha256=sha256, git_sha=git_sha, job=job):
        place_file(blob_path, target)
        return target

    for candidate in search_paths:
        if _matches(candidate, size=size, sha256=sha256, git_sha=git_sha, job=job):
            if blob_path is not None:
                blobs.mkdir(parents=True, exist_ok=True)
                place_file(candidate, blob_path)
                place_file(blob_path, target)
            else:
                place_file(candidate, target)
            return target

    partial = _download_resumable(
        url, target, size=size, sha256=sha256, git_sha=git_sha, job=job, user_agent=user_agent
    )
    if blob_path is not None:
        blobs.mkdir(parents=True, exist_ok=True)
        os.replace(partial, blob_path)
        place_file(blob_path, target)
    else:
        target.parent.mkdir(parents=True, exist_ok=True)
        os.replace(partial, target)
    return target
