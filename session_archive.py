"""Versioned, checked PostgreSQL + media sessions (no Django import).

A session is a folder of three files that Galaxy collects as a list collection
with the elements database, media and manifest."""

import json
import os
import re
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import tarfile
import tempfile
import time

from galaxy_runtime import MEDIA_DIR, bootstrap_user, digest

VERSION = "26.10"
COMMIT_FILE = Path("/opt/galaxy/upstream-commit")
DATABASE = "database.data"
MEDIA = "media.tar"
MANIFEST = "manifest.json"
# Export archives (media/users/<id>/) are already Galaxy outputs and contain the
# page images again; archiving them made every resumed session carry all earlier exports.
EXCLUDED_MEDIA = {"users"}


def database_environment():
    return {
        **os.environ,
        "PGHOST": os.getenv("SQL_HOST", "localhost"),
        "PGPORT": os.getenv("SQL_PORT", "5432"),
        "PGDATABASE": os.getenv("POSTGRES_DB", "escriptorium"),
        "PGUSER": os.getenv("POSTGRES_USER", "escriptorium"),
        "PGPASSWORD": os.getenv("POSTGRES_PASSWORD", "escriptorium"),
    }


def identity():
    version = subprocess.check_output(["pg_dump", "--version"], text=True)
    return {
        "schema_version": 2,
        "escriptorium_version": VERSION,
        "escriptorium_commit": COMMIT_FILE.read_text().strip(),
        "postgres_major": int(re.search(r"PostgreSQL\) (\d+)", version)[1]),
    }


def version(value):
    return tuple(int(part) for part in re.findall(r"\d+", str(value or "")))


def restorable(manifest, current):
    """Archives from the same or an older release can get restored because pg_restore can read dumps of
    older PostgreSQL versions after Django migrations. """
    old_release = version(manifest.get("escriptorium_version"))
    old_postgres = manifest.get("postgres_major")
    # compare version tuple for escritproium and postgres, require save version <= tool version
    return (
        manifest.get("schema_version") == current["schema_version"]
        and bool(old_release)
        and old_release <= version(current["escriptorium_version"])
        and isinstance(old_postgres, int)
        and old_postgres <= current["postgres_major"]
    )


def verify(path, *, compatible=True):
    """Check the manifest, file sizes and hashes, and reject links, traversal and
    duplicate members in the media tar."""
    path = Path(path)
    if (path / MANIFEST).stat().st_size > 16 * 1024 * 1024:
        raise ValueError("Session manifest is too large")
    manifest = json.loads((path / MANIFEST).read_text())
    if compatible and not restorable(manifest, identity()):
        raise ValueError(
            "Session was saved by a newer or incompatible eScriptorium or PostgreSQL version"
        )
    if manifest.get("schema_version") != 2 or set(manifest.get("files", {})) != {
        DATABASE,
        MEDIA,
    }:
        raise ValueError("Invalid session manifest")
    for name, expected in manifest["files"].items():
        if (path / name).stat().st_size != expected["size"] or digest(
            path / name
        ) != expected["sha256"]:
            raise ValueError(f"Session checksum failed: {name}")
    with tarfile.open(path / MEDIA, "r:") as archive:
        names = set()
        for member in archive.getmembers():
            name = PurePosixPath(member.name)
            if (
                not member.isfile()
                or name.is_absolute()
                or ".." in name.parts
                or str(name) != member.name
                or member.name in names
            ):
                raise ValueError(f"Invalid session media path: {member.name}")
            names.add(member.name)
    return manifest


def create(destination, *, timeout=300):
    """Write the session folder next to the destination and swap it in, so a failed
    or interrupted save keeps the previous checkpoint."""
    destination = Path(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    with tempfile.TemporaryDirectory(
        prefix=".session-", dir=destination.parent
    ) as temporary:
        session = Path(temporary) / "session"
        session.mkdir()
        subprocess.run(
            ["pg_dump", "--format=custom", "--file", str(session / DATABASE)],
            env=database_environment(),
            check=True,
            timeout=timeout,
        )
        with tarfile.open(session / MEDIA, "w") as archive:
            if MEDIA_DIR.exists():
                for path in sorted(MEDIA_DIR.rglob("*")):
                    name = path.relative_to(MEDIA_DIR)
                    if name.parts[0] in EXCLUDED_MEDIA:
                        continue
                    if path.is_symlink():
                        raise ValueError(f"Cannot archive a symlink in media: {path}")
                    if path.is_file():
                        if time.monotonic() - started >= timeout:
                            raise TimeoutError("Session backup timed out")
                        archive.add(path, arcname=str(name), recursive=False)
        manifest = {
            **identity(),
            "created_at": time.time(),
            "bootstrap_user": bootstrap_user(),
            "files": {
                name: {
                    "size": (session / name).stat().st_size,
                    "sha256": digest(session / name),
                }
                for name in (DATABASE, MEDIA)
            },
        }
        (session / MANIFEST).write_text(json.dumps(manifest))
        verify(session)
        for name in (DATABASE, MEDIA, MANIFEST):
            with (session / name).open("rb") as written:
                os.fsync(written.fileno())
        if destination.exists():
            destination.rename(Path(temporary) / "previous")
        session.rename(destination)
    return manifest


def restore(source, *, timeout=300):
    source = Path(source)
    manifest = verify(source)
    if os.getenv("BOOTSTRAP_USER") and os.environ["BOOTSTRAP_USER"] != manifest.get(
        "bootstrap_user", "admin"
    ):
        raise ValueError("Restore with the original BOOTSTRAP_USER or leave it unset")
    subprocess.run(
        [
            "pg_restore",
            "--exit-on-error",
            "--no-owner",
            "--no-privileges",
            "--dbname",
            os.getenv("POSTGRES_DB", "escriptorium"),
            str(source / DATABASE),
        ],
        env=database_environment(),
        check=True,
        timeout=timeout,
    )
    with tarfile.open(source / MEDIA, "r:") as archive:
        # All members were validated; copy regular files without applying archive modes.
        for member in archive.getmembers():
            target = MEDIA_DIR / member.name
            target.parent.mkdir(parents=True, exist_ok=True)
            with archive.extractfile(member) as data, target.open("wb") as output:
                shutil.copyfileobj(data, output)
    return manifest
