"""A dataset run split into sessions, each on its own cluster (GitHub Actions)."""

import json
from datetime import timedelta

import pytest

from chaos_runner.catalog import Catalog
from chaos_runner.cli import main
from chaos_runner.labels import LabelWriter, SealError, merge, read, verify
from chaos_runner.runner import Runner
from chaos_runner.schedule import BENIGN, FAULT, FAULT_FREE, SKIPPED, Item, estimate_s, plan, session_seed, sessions
from tests.fakes import FakeClock, FakeCluster


@pytest.fixture(scope="module")
def catalog():
    return Catalog.load()


def test_the_sessions_share_the_plan_and_fit_into_a_job(catalog):
    for seed in range(20):
        items = plan(catalog, seed)
        parts = sessions(items, 27)
        assert sorted(i.id for p in parts for i in p) == [i.id for i in items]  # every item once
        assert all([i.id for i in p] == sorted(i.id for i in p) for p in parts)
        # dataset.yml: 348 minutes, less 17 for make up, 5 to settle, 65 of warm-up, 25 of tail and 15 of slack
        assert max(sum(estimate_s(i) + i.gap_s for i in p) - p[-1].gap_s for p in parts) < 221 * 60


def test_every_session_draws_the_same_seed_from_the_secret():
    assert session_seed("secret", "run-1") == session_seed("secret", "run-1")
    assert session_seed("secret", "run-1") != session_seed("secret", "run-2")
    assert session_seed("secret", "run-1") != session_seed("other", "run-1")
    with pytest.raises(ValueError, match="empty"):
        session_seed("", "run-1")


def test_an_item_that_would_run_over_the_deadline_is_skipped(tmp_path, catalog):
    clock = FakeClock()
    start, until = clock(), clock() + timedelta(minutes=45)
    items = [
        Item(id="i001", kind=FAULT_FREE, duration_s=1200, gap_s=2400),                    # 20 min, then a gap of 40
        Item(id="i002", kind=FAULT, duration_s=600, gap_s=600, fault="F10", target="redis"),
        Item(id="i003", kind=BENIGN, duration_s=300, gap_s=600, target="gateway"),
    ]
    writer = LabelWriter(tmp_path / "s01", repo_root=tmp_path / "repo")
    cluster = FakeCluster(clock)
    Runner(cluster, catalog, clock=clock, sleep=clock.sleep, log=lambda _: None).run(
        items, writer, "run-x", 1, until=until, extra={"session": "s01", "of": 2})
    records = read(writer.path)
    assert [r["kind"] for r in records] == ["run-start", FAULT_FREE, SKIPPED, SKIPPED, "run-end"]
    assert records[0]["session"] == "s01" and records[2]["planned"]["fault"] == "F10"
    assert clock() == start + timedelta(minutes=45)  # the gap stopped at the deadline
    assert "apply" not in cluster.names()


def make_sessions(tmp_path, catalog, n=2, run="run-x", seed=5, skip=()):
    items = plan(catalog, seed, faults=["F05", "F10"], repeats=2, fault_free=1, benign=1)
    found = {}
    for k, part in enumerate(sessions(items, n), start=1):
        name, clock = f"s{k:02d}", FakeClock()  # the sessions run at the same time
        if name in skip:
            continue
        writer = LabelWriter(tmp_path / "in" / name, repo_root=tmp_path / "repo")
        Runner(FakeCluster(clock), catalog, clock=clock, sleep=clock.sleep, log=lambda _: None).run(
            part, writer, run, seed, until=clock() + timedelta(hours=9), extra={"session": name, "of": n})
        (writer.run_dir / "seal.json").write_text(json.dumps({"session": name, "head_sha256": writer.head}))
        found[name] = (writer.path, writer.head)
    return items, found


def merged(tmp_path, found, to="out", **kw):
    writer = LabelWriter(tmp_path / to, repo_root=tmp_path / "repo")
    return merge(writer, "run-x", found, **kw), writer


def test_merged_sessions_are_one_sealed_run(tmp_path, catalog):
    items, found = make_sessions(tmp_path, catalog)
    seal, writer = merged(tmp_path, found)
    assert verify(writer.path, seal["head_sha256"])[0] == seal["records"] == len(items) + 2
    records = read(writer.path)
    assert records[0]["kind"] == "run-start" and records[-1]["kind"] == "run-end"
    assert {r["session"] for r in records[1:-1]} == {"s01", "s02"}
    assert sorted(r["item"] for r in records[1:-1]) == [i.id for i in items]
    assert [s["head_sha256"] for s in seal["sessions"]] == [found[n][1] for n in ("s01", "s02")]
    again, _ = merged(tmp_path, found, to="again")
    assert again == seal  # wherever and whenever it is merged


def test_a_session_that_was_changed_or_is_missing_or_belongs_elsewhere_is_refused(tmp_path, catalog):
    _, found = make_sessions(tmp_path, catalog)
    path, head = found["s01"]
    with pytest.raises(SealError, match="head is"):
        merged(tmp_path, {**found, "s01": (path, "0" * 64)}, to="a")
    with pytest.raises(SealError, match="sessions missing: s02"):
        merged(tmp_path, {"s01": found["s01"]}, to="b")
    seal, _ = merged(tmp_path, {"s01": found["s01"]}, to="c", allow_missing=True)
    assert seal["missing_sessions"] == ["s02"]
    _, other = make_sessions(tmp_path / "other", catalog, seed=6)
    with pytest.raises(SealError, match="agree on seed"):
        merged(tmp_path, {"s01": found["s01"], "s02": other["s02"]}, to="d")
    with pytest.raises(SealError, match="not session s02"):
        merged(tmp_path, {"s01": found["s01"], "s02": found["s01"]}, to="e")


def test_merge_from_the_command_line(tmp_path, catalog, capsys):
    make_sessions(tmp_path, catalog)
    args = ["merge", "--run", "run-x", "--dir", str(tmp_path / "in"), "--labels-dir", str(tmp_path / "labels"),
            "--seal-out", str(tmp_path / "seals" / "run-x.json")]
    assert main(args) == 0
    seal = json.loads((tmp_path / "seals" / "run-x.json").read_text())
    verify(tmp_path / "labels" / "run-x" / "labels.jsonl", seal["head_sha256"])
    assert main(args) == 2 and "already has labels" in capsys.readouterr().err
