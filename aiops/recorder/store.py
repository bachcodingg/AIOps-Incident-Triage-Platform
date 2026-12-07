"""Read a recording back: its chunks, in order, and the hashes that pin them.

A recording is one cluster's timeline. One made on GitHub Actions is a set of
them, a directory with a recording per session. Sessions run at the same time on
different clusters, so a set has no timeline of its own: its clocks overlap, and
whoever reads it goes through `sessions()`.
"""

from __future__ import annotations

import gzip
import hashlib
import json
from collections.abc import Iterator
from pathlib import Path
from typing import Any

from .record import file_sha256, parse_iso

DEFAULT_RECORDINGS = Path.home() / ".incidentlens" / "recordings"


def resolve(name_or_path: str | Path) -> Path:
    """A recording directory, or the name of one under ~/.incidentlens/recordings."""
    path = Path(name_or_path)
    if not (path / "recording.json").exists() and (DEFAULT_RECORDINGS / str(name_or_path) / "recording.json").exists():
        return DEFAULT_RECORDINGS / str(name_or_path)
    return path


class Recording:
    def __init__(self, path: Path):
        self.path = Path(path)
        meta = self.path / "recording.json"
        if not meta.exists():
            raise FileNotFoundError(f"{self.path} is not a recording (no recording.json)")
        self.meta: dict[str, Any] = json.loads(meta.read_text(encoding="utf-8"))
        self.chunk_seconds: int = self.meta["chunk_seconds"]
        self._sessions = {name: Recording(self.path / name) for name in self.meta.get("sessions", [])}

    def sessions(self) -> list[tuple[str, Recording]]:
        """(name, recording) of every session; an ordinary recording is its own, unnamed."""
        return list(self._sessions.items()) or [("", self)]

    def session(self, name: str) -> Recording:
        found = dict(self.sessions()).get(name)
        if found is None:
            raise ValueError(f"{self.path} has no session {name!r}")
        return found

    def _one_timeline(self) -> None:
        if self._sessions:
            raise ValueError(f"{self.path} is a set of sessions whose clocks overlap; read them one by one")

    def chunk_paths(self) -> list[Path]:
        if self._sessions:
            return [p for r in self._sessions.values() for p in r.chunk_paths()]
        return sorted((self.path / "chunks").glob("*.json.gz"))

    @staticmethod
    def load(path: Path) -> dict[str, Any]:
        with gzip.open(path, "rb") as f:
            return json.loads(f.read())

    def chunks(self, start: float | None = None, end: float | None = None) -> Iterator[dict[str, Any]]:
        """Chunks overlapping [start, end), oldest first."""
        self._one_timeline()
        for p in self.chunk_paths():
            chunk = self.load(p)
            t0, t1 = parse_iso(chunk["start"]), parse_iso(chunk["end"])
            if (start is None or t1 > start) and (end is None or t0 < end):
                yield chunk

    def span(self) -> tuple[float, float] | None:
        if self._sessions:
            spans = [s for r in self._sessions.values() if (s := r.span())]
            return (min(s[0] for s in spans), max(s[1] for s in spans)) if spans else None
        paths = self.chunk_paths()
        if not paths:
            return None
        first, last = self.load(paths[0]), self.load(paths[-1])
        return parse_iso(first["start"]), parse_iso(last["end"])

    def gaps(self) -> list[tuple[float, float]]:
        """Missing stretches between the first and the last chunk."""
        self._one_timeline()
        starts = [parse_iso(self.load(p)["start"]) for p in self.chunk_paths()]
        return [(a + self.chunk_seconds, b) for a, b in zip(starts, starts[1:]) if b - a > self.chunk_seconds]

    def covered(self, start: float, end: float) -> bool:
        span = self.span()
        if span is None or start < span[0] or end > span[1]:
            return False
        return not any(g0 < end and g1 > start for g0, g1 in self.gaps())

    def manifest(self) -> dict[str, Any]:
        if self._sessions:
            return {"sessions": [[name, r.sha256()] for name, r in self._sessions.items()]}
        return {"queries_sha256": self.meta["queries_sha256"], "chunk_seconds": self.chunk_seconds,
                "chunks": [[p.name, file_sha256(p)] for p in self.chunk_paths()]}

    def sha256(self) -> str:
        canonical = json.dumps(self.manifest(), sort_keys=True, separators=(",", ":"))
        return hashlib.sha256(canonical.encode("utf-8")).hexdigest()


def join(directory: Path) -> Recording:
    """Make a set out of the recordings in a directory, one per session."""
    directory = Path(directory)
    parts = [Recording(m.parent) for m in sorted(directory.glob("*/recording.json"))]
    if not parts:
        raise FileNotFoundError(f"no recordings in {directory}")
    first = parts[0].meta
    for r in parts:
        for key in ("queries_sha256", "chunk_seconds", "format"):
            if r.meta[key] != first[key]:
                raise ValueError(f"{r.path.name} and {parts[0].path.name} differ in {key}: not one dataset")
    meta = {k: v for k, v in first.items() if k not in ("created", "context")}
    meta |= {"name": directory.name, "sessions": [r.path.name for r in parts]}
    (directory / "recording.json").write_text(json.dumps(meta, indent=1) + "\n", encoding="utf-8")
    return Recording(directory)
