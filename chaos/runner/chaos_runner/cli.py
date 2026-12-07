"""chaos-runner: inject the faults in chaos/catalog.yaml and seal the ground truth.

  chaos-runner list                      the catalog
  chaos-runner inject F05 --check        one fault now, and prove its symptom (the dry run)
  chaos-runner run                       a dataset run: the whole catalog at random times
  chaos-runner session --session 3 --of 27   one part of a dataset run (GitHub Actions)
  chaos-runner merge --run RUN --dir DIR     the sessions' labels as one run
  chaos-runner verify labels.jsonl       check a labels file against its published head
  chaos-runner cleanup                   undo what an interrupted run left behind
"""

from __future__ import annotations

import argparse
import json
import os
import secrets
import subprocess
import sys
import urllib.parse
from datetime import datetime, timedelta, timezone
from pathlib import Path

from .catalog import Catalog, CatalogError, parse_duration, render
from .cluster import Cluster
from .injectors import cleanup
from .labels import DEFAULT_LABELS_DIR, LabelWriter, SealError, merge, verify
from .runner import Runner, iso
from .schedule import FAULT, Item, plan, session_seed, sessions, summary


def _cluster(args: argparse.Namespace) -> Cluster:
    return Cluster(context=args.context, kubectl=args.kubectl, docker=args.docker, kind=args.kind,
                   kind_cluster=args.kind_cluster, base_tag=args.base_tag)


def _stamp() -> str:
    return datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def dashboard_path(fault, variables: dict[str, str], start: datetime) -> str:
    query = {"orgId": "1", "from": str(int((start - timedelta(minutes=10)).timestamp() * 1000)), "to": "now", "kiosk": ""}
    for k, v in fault.dashboard.get("vars", {}).items():
        query[f"var-{k}"] = render(v, variables)
    return f"/d/{fault.dashboard['uid']}?{urllib.parse.urlencode(query)}"


def cmd_list(args: argparse.Namespace, catalog: Catalog) -> int:
    for f in catalog.faults.values():
        levels = sorted({i for t in f.targets for i in f.intensities_for(t) if i is not None},
                        key=lambda i: (float(i.rstrip("ms")) if i.rstrip("ms").replace(".", "").isdigit() else 0, i))
        print(f"{f.id}  {f.name:<42} {f.injector:<15} {', '.join(f.targets)}"
              + (f"  [{', '.join(levels)}]" if levels else ""))
    return 0


def cmd_plan(args: argparse.Namespace, catalog: Catalog) -> int:
    items = plan(catalog, args.seed, faults=args.faults, repeats=args.repeats)
    print(summary(items))
    if args.out:
        Path(args.out).write_text(json.dumps([i.to_dict() for i in items], indent=1), encoding="utf-8")
        print(f"wrote {args.out}. A plan says when every fault happens: keep it with the labels, not in the repository.")
    return 0


def cmd_inject(args: argparse.Namespace, catalog: Catalog) -> int:
    fault = catalog.fault(args.fault)
    target = args.target or next(iter(fault.targets))
    if target not in fault.targets:
        raise CatalogError(f"{fault.id} has no target {target}; choose one of {', '.join(fault.targets)}")
    levels = fault.intensities_for(target)
    intensity = args.intensity or levels[-1]  # the strongest, so the dry run's symptom is clear
    duration = parse_duration(args.duration) if args.duration else fault.duration[0]
    item = Item(id=f"d{_stamp()[-7:-1]}", kind=FAULT, duration_s=duration, gap_s=0,
                fault=fault.id, target=target, intensity=intensity)

    def on_symptom(label: dict) -> None:
        if not args.on_symptom:
            return
        variables = catalog.variables(fault, target, intensity, duration)
        start = datetime.fromisoformat(label["start"].replace("Z", "+00:00"))
        env = {**os.environ, "CHAOS_FAULT": fault.id, "CHAOS_TARGET": target,
               "CHAOS_DASHBOARD_PATH": dashboard_path(fault, variables, start)}
        subprocess.run(args.on_symptom, shell=True, env=env, check=False)

    runner = Runner(_cluster(args), catalog, poll_s=args.poll)
    label = runner.inject(item, check_symptom=args.check,
                          symptom_timeout_s=parse_duration(args.symptom_timeout),
                          stop_after_symptom_s=parse_duration(args.stop_after_symptom) if args.check else None,
                          on_symptom=on_symptom)
    writer = LabelWriter(Path(args.labels_dir) / f"dryrun-{_stamp()}")
    writer.write(label)
    print(json.dumps(label, indent=1))
    print(f"label written to {writer.path}")
    if not args.check:
        return 0
    failures = []
    if label.get("error"):
        failures.append(f"injection failed: {label['error']}")
    if label.get("symptom_before"):
        failures.append("the symptom was already there before the fault")
    if not label.get("symptom_seen"):
        failures.append("the symptom never showed up")
    if not label.get("recovered"):
        failures.append("the system did not recover")
    for f in failures:
        print(f"FAIL {fault.id}: {f}", file=sys.stderr)
    return 1 if failures else 0


def cmd_run(args: argparse.Namespace, catalog: Catalog) -> int:
    seed = args.seed if args.seed is not None else secrets.randbits(32)
    items = plan(catalog, seed, faults=args.faults, repeats=args.repeats, fault_free=args.fault_free, benign=args.benign)
    run_id = f"run-{_stamp()}"
    writer = LabelWriter(Path(args.labels_dir) / run_id)
    print(f"{run_id}: {summary(items)}")
    print(f"labels: {writer.path} (sealed: keep them away from the AIOps layer)")
    started = iso(datetime.now(timezone.utc))
    try:
        head = Runner(_cluster(args), catalog, poll_s=args.poll).run(items, writer, run_id, seed)
    finally:
        seal = {"run": run_id, "started": started, "ended": iso(datetime.now(timezone.utc)),
                "records": writer.count, "head_sha256": writer.head}
        print(json.dumps(seal, indent=1))
        if args.seal_out:
            Path(args.seal_out).write_text(json.dumps(seal, indent=1) + "\n", encoding="utf-8")
            print(f"wrote the public seal to {args.seal_out}; commit it")
    print(f"done, head {head}")
    return 0


def cmd_session(args: argparse.Namespace, catalog: Catalog) -> int:
    if not 1 <= args.session <= args.of:
        raise CatalogError(f"session {args.session} of {args.of}")
    seed = session_seed(os.getenv(args.key_env, ""), args.run)
    items = plan(catalog, seed, faults=args.faults, repeats=args.repeats, fault_free=args.fault_free, benign=args.benign)
    mine = sessions(items, args.of)[args.session - 1]
    name = f"s{args.session:02d}"
    writer = LabelWriter(Path(args.labels_dir) / name)
    if writer.count:
        raise SealError(f"{writer.path} already has labels; a session starts from nothing")
    until = datetime.fromisoformat(args.until.replace("Z", "+00:00"))
    print(f"{args.run} {name} of {args.of}: {summary(mine)}; until {iso(until)}")
    extra = {"session": name, "of": args.of, "attempt": args.attempt}
    try:
        Runner(_cluster(args), catalog, poll_s=args.poll).run(mine, writer, args.run, seed, until=until, extra=extra)
    finally:
        seal = {"run": args.run, "session": name, "of": args.of, "records": writer.count, "head_sha256": writer.head}
        Path(args.seal_out).write_text(json.dumps(seal, indent=1) + "\n", encoding="utf-8")
    return 0


def cmd_merge(args: argparse.Namespace, catalog: Catalog) -> int:
    found = {}
    for seal_path in sorted(Path(args.dir).glob("s*/seal.json")):
        seal = json.loads(seal_path.read_text(encoding="utf-8"))
        found[seal["session"]] = (seal_path.with_name("labels.jsonl"), seal["head_sha256"])
    seal = merge(LabelWriter(Path(args.labels_dir) / args.run), args.run, found, allow_missing=args.allow_missing)
    Path(args.seal_out).parent.mkdir(parents=True, exist_ok=True)
    Path(args.seal_out).write_text(json.dumps(seal, indent=1) + "\n", encoding="utf-8")
    print(f"{args.run}: {len(found)} sessions, {seal['records']} records, head {seal['head_sha256']}")
    print(f"wrote the public seal to {args.seal_out}; commit it")
    return 0


def cmd_verify(args: argparse.Namespace, catalog: Catalog) -> int:
    expected = args.head
    if args.seal:
        expected = json.loads(Path(args.seal).read_text(encoding="utf-8"))["head_sha256"]
    count, head = verify(Path(args.labels), expected)
    print(f"ok: {count} records, head {head}")
    return 0


def cmd_cleanup(args: argparse.Namespace, catalog: Catalog) -> int:
    for line in cleanup(_cluster(args), catalog.rollouts()):
        print(line)
    return 0


def parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="chaos-runner", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--catalog", default=None, help="default: chaos/catalog.yaml")
    p.add_argument("--context", default=os.getenv("CONTEXT", "kind-incidentlens"))
    p.add_argument("--kubectl", default=os.getenv("KUBECTL", "kubectl"))
    p.add_argument("--docker", default=os.getenv("DOCKER", "docker"))
    p.add_argument("--kind", default=os.getenv("KIND", "kind"))
    p.add_argument("--kind-cluster", default=os.getenv("CLUSTER", "incidentlens"))
    p.add_argument("--base-tag", default=os.getenv("TAG", "dev"), help="image tag bad releases are built from")
    p.add_argument("--poll", type=float, default=15, help="seconds between checks")
    sub = p.add_subparsers(dest="command", required=True)

    sub.add_parser("list", help="show the catalog").set_defaults(func=cmd_list)

    s = sub.add_parser("plan", help="draw a schedule and summarise it")
    s.add_argument("--seed", type=int, required=True)
    s.add_argument("--faults", type=lambda v: v.split(","), default=None)
    s.add_argument("--repeats", type=int, default=None)
    s.add_argument("--out")
    s.set_defaults(func=cmd_plan)

    s = sub.add_parser("inject", help="inject one fault now (the dry run with --check)")
    s.add_argument("fault")
    s.add_argument("--target")
    s.add_argument("--intensity")
    s.add_argument("--duration", help="default: the fault's shortest duration")
    s.add_argument("--check", action="store_true", help="require the symptom before/during and recovery after")
    s.add_argument("--symptom-timeout", default="6m")
    s.add_argument("--stop-after-symptom", default="90s", help="with --check: end the fault this long after its symptom")
    s.add_argument("--on-symptom", help="shell command run once the symptom shows (CHAOS_DASHBOARD_PATH is set)")
    s.add_argument("--labels-dir", default=str(DEFAULT_LABELS_DIR))
    s.set_defaults(func=cmd_inject)

    s = sub.add_parser("run", help="a dataset run: the catalog at random times, labels sealed")
    s.add_argument("--seed", type=int, default=None, help="default: random, and recorded in the sealed labels")
    s.add_argument("--faults", type=lambda v: v.split(","), default=None)
    s.add_argument("--repeats", type=int, default=None)
    s.add_argument("--fault-free", type=int, default=None)
    s.add_argument("--benign", type=int, default=None)
    s.add_argument("--labels-dir", default=str(DEFAULT_LABELS_DIR))
    s.add_argument("--seal-out", help="where to write the public seal (run id, record count, head hash)")
    s.set_defaults(func=cmd_run)

    s = sub.add_parser("session", help="one part of a dataset run, on its own cluster (GitHub Actions)")
    s.add_argument("--run", required=True, help="the run's id, the same in every session")
    s.add_argument("--session", type=int, required=True)
    s.add_argument("--of", type=int, required=True)
    s.add_argument("--until", required=True, help="ISO time; an item that would end later is skipped")
    s.add_argument("--key-env", default="DATASET_KEY", help="environment variable with the secret the seed comes from")
    s.add_argument("--attempt", type=int, default=int(os.getenv("GITHUB_RUN_ATTEMPT", "1")))
    s.add_argument("--faults", type=lambda v: v.split(","), default=None)
    s.add_argument("--repeats", type=int, default=None)
    s.add_argument("--fault-free", type=int, default=None)
    s.add_argument("--benign", type=int, default=None)
    s.add_argument("--labels-dir", required=True)
    s.add_argument("--seal-out", required=True)
    s.set_defaults(func=cmd_session)

    s = sub.add_parser("merge", help="the sessions' sealed labels as one run")
    s.add_argument("--run", required=True)
    s.add_argument("--dir", required=True, help="holds sNN/labels.jsonl and sNN/seal.json")
    s.add_argument("--labels-dir", default=str(DEFAULT_LABELS_DIR))
    s.add_argument("--seal-out", required=True)
    s.add_argument("--allow-missing", action="store_true", help="merge although some sessions are missing")
    s.set_defaults(func=cmd_merge)

    s = sub.add_parser("verify", help="check a labels file's hash chain")
    s.add_argument("labels")
    s.add_argument("--head", help="the published head hash")
    s.add_argument("--seal", help="a seal file written by `run --seal-out`")
    s.set_defaults(func=cmd_verify)

    sub.add_parser("cleanup", help="remove chaos objects, release ArgoCD, start stopped nodes").set_defaults(func=cmd_cleanup)
    return p


def main(argv: list[str] | None = None) -> int:
    args = parser().parse_args(argv)
    try:
        catalog = Catalog.load(args.catalog) if args.catalog else Catalog.load()
        return args.func(args, catalog)
    except (CatalogError, SealError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
