"""Sealed ground truth.

Every label is one JSON line in <labels dir>/<run>/labels.jsonl. Each line
carries the SHA-256 of the line before it, so the last line's hash (the head)
pins the whole file: publish the head when a run ends (it goes into Git with the
test-set hash at gate G2) and nobody, including the person who wrote the agent,
can change a label afterwards without the head changing.

Sealed means three things here:
  - the labels live outside the repository, which the AIOps layer, its prompts
    and its tools read; LabelWriter refuses a directory inside it
  - in the cluster, chaos objects live in the `chaos` namespace, which the
    AIOps service account will have no access to (week 6)
  - the published head makes later edits detectable
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
from typing import Any

from .catalog import REPO_ROOT

GENESIS = "0" * 64
DEFAULT_LABELS_DIR = Path.home() / ".incidentlens" / "labels"


class SealError(ValueError):
    pass


def _line_hash(line: str) -> str:
    return hashlib.sha256(line.encode("utf-8")).hexdigest()


def _canonical(record: dict[str, Any]) -> str:
    return json.dumps(record, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def check_sealed_location(path: Path, repo_root: Path = REPO_ROOT) -> None:
    resolved, root = Path(path).resolve(), repo_root.resolve()
    if resolved == root or root in resolved.parents:
        raise SealError(
            f"{path} is inside the repository ({root}). Labels must live where the AIOps "
            f"layer cannot read them; the default is {DEFAULT_LABELS_DIR}."
        )


class LabelWriter:
    def __init__(self, run_dir: Path, repo_root: Path = REPO_ROOT):
        check_sealed_location(run_dir, repo_root)
        self.run_dir = Path(run_dir)
        self.run_dir.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(self.run_dir, 0o700)
        except OSError:  # Windows: permissions come from the user profile instead
            pass
        self.path = self.run_dir / "labels.jsonl"
        self.count, self.head = verify(self.path) if self.path.exists() else (0, GENESIS)

    def write(self, record: dict[str, Any]) -> str:
        line = _canonical({**record, "seq": self.count + 1, "prev": self.head})
        with self.path.open("a", encoding="utf-8", newline="\n") as f:
            f.write(line + "\n")
            f.flush()
            os.fsync(f.fileno())
        self.count += 1
        self.head = _line_hash(line)
        return self.head


def verify(path: Path, expected_head: str | None = None) -> tuple[int, str]:
    """Check the chain from the first line to the last. Returns (records, head)."""
    head, count = GENESIS, 0
    for n, line in enumerate(Path(path).read_text(encoding="utf-8").splitlines(), start=1):
        if not line.strip():
            continue
        try:
            record = json.loads(line)
        except json.JSONDecodeError as exc:
            raise SealError(f"line {n} is not JSON: {exc}") from None
        if record.get("prev") != head:
            raise SealError(f"line {n} does not follow line {n - 1}: the file was changed")
        if record.get("seq") != count + 1:
            raise SealError(f"line {n} has seq {record.get('seq')}, expected {count + 1}")
        if _canonical(record) != line:
            raise SealError(f"line {n} is not in canonical form: the file was changed")
        head, count = _line_hash(line), count + 1
    if expected_head is not None and head != expected_head:
        raise SealError(f"head is {head}, expected {expected_head}")
    return count, head


def read(path: Path) -> list[dict[str, Any]]:
    verify(path)
    return [json.loads(line) for line in Path(path).read_text(encoding="utf-8").splitlines() if line.strip()]


# --- one run, many sessions -------------------------------------------------------
def merge(writer: LabelWriter, run: str, sessions: dict[str, tuple[Path, str]], *,
          allow_missing: bool = False) -> dict[str, Any]:
    """The sessions' labels as one run: name -> (labels.jsonl, its published head).

    Every session has its own chain, sealed when its job ended. Each is checked
    against its head, and the merged chain starts with all of them, so the merged
    head pins the originals too. Nothing in it depends on when or where it was
    merged: the same sessions always give the same head. Returns the seal.
    """
    if writer.count:
        raise SealError(f"{writer.path} already has labels")
    starts: dict[str, dict[str, Any]] = {}
    bodies: dict[str, list[dict[str, Any]]] = {}
    heads = []
    for name in sorted(sessions):
        path, head = sessions[name]
        count, _ = verify(path, head)
        records = read(path)
        start = records[0] if records else {}
        if start.get("kind") != "run-start" or start.get("run") != run or start.get("session") != name:
            raise SealError(f"{path} is not session {name} of {run}")
        starts[name], bodies[name] = start, records[1:]
        heads.append({"session": name, "records": count, "head_sha256": head})
    if not starts:
        raise SealError(f"no sessions of {run}")
    first = next(iter(starts.values()))
    for key in ("seed", "catalog_sha256", "of"):
        if len({s.get(key) for s in starts.values()}) != 1:
            raise SealError(f"the sessions do not agree on {key}: they are not one run")
    missing = sorted({f"s{k:02d}" for k in range(1, int(first["of"]) + 1)} - set(starts))
    if missing and not allow_missing:
        raise SealError(f"sessions missing: {', '.join(missing)}. Re-run their jobs, or merge without them "
                        f"(--allow-missing), which the labels then say")
    ends = [r["at"] for body in bodies.values() for r in body if r.get("kind") == "run-end"]
    started = min(s["at"] for s in starts.values())
    writer.write({"kind": "run-start", "run": run, "seed": first["seed"], "at": started,
                  "catalog_sha256": first["catalog_sha256"], "sessions": heads, "missing_sessions": missing})
    for name, body in bodies.items():
        for r in body:
            if r.get("kind") != "run-end":
                writer.write({**{k: v for k, v in r.items() if k not in ("seq", "prev")}, "session": name})
    ended = max(ends, default=started)
    writer.write({"kind": "run-end", "run": run, "at": ended})
    return {"run": run, "started": started, "ended": ended, "records": writer.count,
            "head_sha256": writer.head, "sessions": heads, "missing_sessions": missing}
