"""A dataset made of sessions, from its merged labels to the triage scores."""

import json

import pytest

from chaos_runner.labels import LabelWriter, merge
from correlator.correlate import correlate, select
from correlator.graph import ServiceGraph
from detector.alerts import Alert, iso, read_alerts
from detector.cli import main as detector
from harness import gate3
from harness.dataset import build, freeze, verify_lock
from harness.score import score
from harness.triage import match, run_set
from recorder.store import join
from tests.synth import T0, make_chunks, write_recording
from triage.run import load_config

FAULT_AT = T0 + 5400


def catalog_errors(metric, component, t, v):
    if FAULT_AT <= t < FAULT_AT + 600 and component == "catalog":
        return {"errors": v + 1.0, "latency_p95": v * 10}.get(metric, v)
    return v


@pytest.fixture
def dataset(tmp_path):
    """Two sessions at the same time: a catalog fault in s01, while s02 is quiet."""
    write_recording(tmp_path / "rec" / "s01", make_chunks(2.5, seed=1, modify=catalog_errors))
    write_recording(tmp_path / "rec" / "s02", make_chunks(2.5, seed=2))
    recording = join(tmp_path / "rec")
    fault = {"kind": "fault", "fault": "F02", "target": "catalog", "start": iso(FAULT_AT), "end": iso(FAULT_AT + 600),
             "root_cause": {"component": "catalog", "category": "bad-release"}, "correct_action": "rollback"}
    items = {"s01": [fault], "s02": [{"kind": "fault-free", "start": iso(FAULT_AT), "end": iso(FAULT_AT + 1800)},
                                     {"kind": "skipped", "item": "i9"}]}
    found = {}
    for name, records in items.items():
        w = LabelWriter(tmp_path / "in" / name)
        w.write({"kind": "run-start", "run": "run-x", "session": name, "of": 2, "seed": 1, "catalog_sha256": "c",
                 "at": iso(T0)})
        for r in records:
            w.write(r)
        w.write({"kind": "run-end", "run": "run-x", "at": iso(T0 + 9000)})
        found[name] = (w.path, w.head)
    writer = LabelWriter(tmp_path / "labels" / "run-x")
    seal = merge(writer, "run-x", found)
    seals = tmp_path / "repo" / "eval" / "seals"
    seals.mkdir(parents=True)
    (seals / "run-x.json").write_text(json.dumps(seal))
    return recording, writer.path, seals / "run-x.json"


def test_freeze_and_verify(dataset, tmp_path):
    recording, labels, seal = dataset
    lock_path = tmp_path / "repo" / "eval" / "dataset" / "run-x.lock.json"
    lock = freeze(labels, seal, recording.path, lock_path)
    assert lock["recording"]["sessions"] == 2 and lock["excluded"] == {"no time left": 1}
    assert verify_lock(lock_path, labels, recording.path) == []
    recording.session("s02").chunk_paths()[0].write_bytes(b"x")
    assert "recording: its chunks changed since the freeze" in verify_lock(lock_path, labels, recording.path)


def test_an_incident_needs_telemetry_from_its_own_session(dataset):
    recording, labels, seal = dataset
    for p in recording.session("s01").chunk_paths()[-6:]:  # s02 still covers that half hour
        p.unlink()
    lock, _ = build(labels, seal, recording.path)
    assert lock["excluded"] == {"no time left": 1}         # the recording still reaches 20 minutes past the fault
    for p in recording.session("s01").chunk_paths()[-6:]:
        p.unlink()
    lock, _ = build(labels, seal, recording.path)
    assert lock["excluded"] == {"no time left": 1, "telemetry gap": 1}


def test_only_the_faults_own_session_detects_it():
    items = [{"kind": "fault", "fault": "F02", "session": "s01", "start": iso(T0), "end": iso(T0 + 600)},
             {"kind": "fault-free", "session": "s02", "start": iso(T0), "end": iso(T0 + 3600)}]
    other = [Alert("burn-rate", "X", "gateway", T0 + 60, T0 + 90, session="s03")]
    r = score(other, items, ServiceGraph.load())["B2"]
    assert r["recall"] == 0 and r["false_alarms_per_day"] == 0
    both = [Alert("burn-rate", "X", "gateway", T0 + 60, T0 + 90, session=s) for s in ("s01", "s02")]
    r = score(both, items, ServiceGraph.load())["B2"]
    assert r["recall"] == 1 and r["alerts_per_incident"] == 1 and r["false_alarms_per_day"] == pytest.approx(24)


def test_triage_replays_the_incidents_own_session(dataset, tmp_path):
    recording, labels, seal = dataset
    assert detector(["run", "--recording", str(recording.path)]) == 0
    alerts = read_alerts(recording.path / "alerts.jsonl")
    incidents = [i.to_dict() for i in correlate(select(alerts, ("burn-rate", "anomaly")), ServiceGraph.load())]
    _, sealed = build(labels, seal, recording.path)
    items = sealed["tuning"] + sealed["test"]
    [(item, hit)] = match(items, incidents)
    assert hit is not None and hit["session"] == item["session"] == "s01"
    assert match([{**item, "session": "s02"}], [hit])[0][1] is None
    rows = run_set(recording, items, incidents, "B2", [0], tmp_path / "runs", log=lambda _: None)
    assert rows[0]["detected"] and rows[0]["verdict_top"]["component"] == "catalog"


def test_the_g3_lock_covers_every_sessions_alerts(dataset, tmp_path):
    recording, _, seal = dataset
    detector(["run", "--recording", str(recording.path)])
    (recording.path / "incidents-B2.jsonl").write_text("")
    state = gate3.state(dataset_lock=seal, recording=recording.path, variants=["B2"], seeds=[0], cfg=load_config())
    assert set(state["detected"]) == {"alerts.jsonl", "incidents-B2.jsonl", "s01/alerts.jsonl", "s02/alerts.jsonl"}
