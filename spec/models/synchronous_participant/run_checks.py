#!/usr/bin/env python3
"""Run pinned, bounded synchronous participant cases outside the source tree."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--jar", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--java", default="java")
    parser.add_argument("--case", action="append", dest="selected")
    args = parser.parse_args()
    root = Path(__file__).resolve().parent
    jar = args.jar.resolve()
    if sha256(jar) != "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88":
        parser.error("TLC JAR differs from the pinned tool")
    output = args.output.resolve()
    if output == root or root in output.parents:
        parser.error("--output must be outside the model source directory")
    output.mkdir(parents=True, exist_ok=True)
    cases = json.loads((root / "cases.json").read_text())["cases"]
    for case in cases:
        if (root / (case["id"] + ".cfg")).read_text() != case["configuration"]:
            parser.error("manifest/config mismatch: " + case["id"])
    if args.selected:
        unknown = set(args.selected) - {case["id"] for case in cases}
        if unknown:
            parser.error("unknown cases: " + ", ".join(sorted(unknown)))
        cases = [case for case in cases if case["id"] in args.selected]
    if not cases:
        parser.error("empty selection")
    model = root / "SynchronousParticipant.tla"
    initial_sources = {p.name: sha256(p) for p in sorted(root.iterdir()) if p.is_file()}
    version = subprocess.run([args.java, "-version"], text=True, capture_output=True)
    results = []
    for case in cases:
        work = output / case["id"]
        work.mkdir(exist_ok=True)
        cfg = work / (case["id"] + ".cfg")
        cfg.write_text(case["configuration"])
        shutil.copy2(model, work / model.name)
        command = [args.java, "-XX:+UseParallelGC", "-Xmx1024m", "-cp", str(jar),
                   "tlc2.TLC", "-workers", "1", "-config", cfg.name, "SynchronousParticipant"]
        completed = subprocess.run(command, cwd=work, text=True, capture_output=True)
        log = completed.stdout + completed.stderr
        (work / "tlc.log").write_text(log)
        expected = case["expected_result"]
        if expected == "success":
            matched = completed.returncode == 0 and "No error has been found" in log
        elif expected == "temporal_counterexample":
            matched = completed.returncode != 0 and "Temporal properties were violated" in log
        else:
            matched = completed.returncode != 0 and ("Invariant " + case["target"] + " is violated") in log
        counts = re.search(r"(\d+) states generated, (\d+) distinct states found", log)
        row = {k: v for k, v in case.items() if k != "configuration"}
        row.update({"matched_expected_result": matched, "exit_code": completed.returncode,
                    "command": command, "module_sha256": sha256(work / model.name),
                    "config_sha256": sha256(cfg), "log_sha256": sha256(work / "tlc.log"),
                    "generated_states": int(counts[1]) if counts else None,
                    "distinct_states": int(counts[2]) if counts else None,
                    "log": str(work / "tlc.log")})
        results.append(row)
        print(case["id"] + ": " + ("matched" if matched else "UNEXPECTED") +
              " (" + str(row["distinct_states"]) + " states)", flush=True)
    final_sources = {p.name: sha256(p) for p in sorted(root.iterdir()) if p.is_file()}
    stable = initial_sources == final_sources
    summary = {"module": "SynchronousParticipant", "module_sha256": sha256(model),
               "jar_sha256": sha256(jar), "java_version": (version.stdout + version.stderr).strip(),
               "source_inputs_before": initial_sources, "source_inputs_after": final_sources,
               "inputs_unchanged": stable, "results": results,
               "all_expected_results_matched": stable and all(r["matched_expected_result"] for r in results)}
    (output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    return 0 if summary["all_expected_results_matched"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
