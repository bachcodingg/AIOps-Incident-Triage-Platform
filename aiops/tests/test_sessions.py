"""Recordings made of sessions: several clusters at the same time (GitHub Actions)."""

import json
from dataclasses import replace

import pytest

from correlator.cli import main as correlator
from correlator.correlate import correlate
from correlator.graph import ServiceGraph
from detector.alerts import Alert, read_alerts
from detector.anomaly import train_iforest
from detector.cli import load_config, main as detector
from detector.series import load
from recorder.store import Recording, join
from tests.synth import CHUNK, T0, make_chunks, write_recording


def catalog_down(metric, component, t, v):
    """The catalog stops reporting for ten minutes, an hour and a half in."""
    if component == "catalog" and metric == "requests" and T0 + 5400 <= t < T0 + 6000:
        return None
    return v


@pytest.fixture
def dataset(tmp_path):
    write_recording(tmp_path / "set" / "s01", make_chunks(2.5, seed=1, modify=catalog_down))
    write_recording(tmp_path / "set" / "s02", make_chunks(2.5, seed=2))
    return join(tmp_path / "set")


def test_a_set_knows_its_sessions_and_has_no_timeline_of_its_own(dataset):
    assert [n for n, _ in dataset.sessions()] == ["s01", "s02"]
    assert dataset.session("s02").covered(T0, T0 + CHUNK)
    assert len(dataset.chunk_paths()) == 60 and dataset.span() == (T0, T0 + 9000)
    for read in (lambda: list(dataset.chunks()), dataset.gaps, lambda: dataset.covered(T0, T0 + 1)):
        with pytest.raises(ValueError, match="clocks overlap"):
            read()
    with pytest.raises(ValueError, match="no session 's09'"):
        dataset.session("s09")


def test_the_hash_of_a_set_pins_every_session(dataset):
    before = dataset.sha256()
    assert Recording(dataset.path).sha256() == before
    dataset.session("s02").chunk_paths()[3].write_bytes(b"x")
    assert Recording(dataset.path).sha256() != before


def test_an_ordinary_recording_is_its_own_session(tmp_path):
    rec = Recording(write_recording(tmp_path / "r", make_chunks(0.5)))
    assert rec.sessions() == [("", rec)] and rec.session("") is rec


def test_sessions_recorded_with_other_queries_are_not_one_dataset(tmp_path):
    for name in ("s01", "s02"):
        write_recording(tmp_path / name, make_chunks(0.5))
    meta = json.loads((tmp_path / "s02" / "recording.json").read_text())
    (tmp_path / "s02" / "recording.json").write_text(json.dumps({**meta, "queries_sha256": "other"}))
    with pytest.raises(ValueError, match="queries_sha256"):
        join(tmp_path)


def test_alerts_of_different_sessions_are_never_one_incident():
    a = Alert("anomaly", "AnomalyMAD", "catalog", T0, T0 + 300, session="s01")
    incidents = correlate([a, replace(a, session="s02"), replace(a, component="gateway", start=T0 + 30)],
                          ServiceGraph.load())
    assert [(i.id, i.session, i.components) for i in incidents] == [
        ("inc-0001", "s01", ["catalog", "gateway"]), ("inc-0002", "s02", ["catalog"])]
    assert incidents[0].to_dict()["session"] == "s01"
    assert "session" not in correlate([replace(a, session="")], ServiceGraph.load())[0].to_dict()


def test_detection_goes_session_by_session(dataset):
    assert detector(["run", "--recording", str(dataset.path)]) == 0
    alerts = read_alerts(dataset.path / "alerts.jsonl")
    absent = [a for a in alerts if a.name == "AnomalyAbsent"]
    assert [(a.session, a.component) for a in absent] == [("s01", "catalog")]
    # What the agent reads for one of s02's incidents holds nothing of s01's.
    assert not [a for a in read_alerts(dataset.path / "s02" / "alerts.jsonl") if a.name == "AnomalyAbsent"]
    assert correlator(["--recording", str(dataset.path), "--variant", "B2"]) == 0
    incidents = [json.loads(x) for x in (dataset.path / "incidents-B2.jsonl").read_text().splitlines()]
    assert "s01" in {i["session"] for i in incidents}


def test_the_forest_trains_on_every_session_together(tmp_path):
    frames = [load(make_chunks(2, seed=s))[0] for s in (1, 2, 3)]
    models = train_iforest(frames, load_config()["iforest"])
    assert models["gateway"].trained_points == sum(len(f) for f in frames)
    write_recording(tmp_path / "b" / "b01", make_chunks(2, seed=1))
    write_recording(tmp_path / "b" / "b02", make_chunks(2, seed=2))
    join(tmp_path / "b")
    args = ["train", "--recording", str(tmp_path / "b"), "--out", str(tmp_path / "m.pkl"), "--min-hours"]
    assert detector([*args, "5"]) == 2      # 4 hours in all
    assert detector([*args, "3"]) == 0
