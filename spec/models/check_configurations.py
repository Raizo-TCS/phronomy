#!/usr/bin/env python3
"""Check a finite model's standalone TLC configurations and their declared outcomes."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


TLC_SHA256 = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def check_case(source, output, jar, name, case):
    model = source / (name + ".tla")
    config = source / (case["id"] + ".cfg")
    with tempfile.TemporaryDirectory(dir=output) as temporary:
        work = Path(temporary)
        for path in (model, config):
            shutil.copyfile(path, work / path.name)
        command = ["java", "-XX:+UseParallelGC", "-Xmx256m", "-cp", str(jar),
                   "tlc2.TLC", "-workers", "1", "-config", config.name, name]
        run = subprocess.run(command, cwd=work, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True)
        log = run.stdout
        log_name = case["id"] + ".log"
        (output / log_name).write_text(log)
    kind = case["kind"]
    if kind in {"safety", "progress"}:
        matched = run.returncode == 0 and "No error has been found" in log
    elif kind == "missing_premise":
        matched = run.returncode != 0 and "Temporal properties were violated" in log
    elif kind in {"witness", "mutation"}:
        matched = run.returncode != 0 and f"Invariant {case['target']} is violated" in log
    else:
        raise ValueError(f"Unknown configuration kind: {kind}")
    counts = re.search(r"(\d+) states generated, (\d+) distinct states found", log)
    return dict(**case, matched=matched, exit=run.returncode, config_sha256=digest(config),
                log_sha256=digest(output / log_name), log=log_name,
                distinct_states=int(counts[2]) if counts else None)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model_directory", type=Path)
    parser.add_argument("--jar", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    source, output, jar = (p.resolve() for p in (args.model_directory, args.output, args.jar))
    if output == source or source in output.parents:
        parser.error("Use an output directory outside the model source directory.")
    if digest(jar) != TLC_SHA256:
        parser.error("Use the pinned TLC 1.7.4 JAR documented with the model.")
    manifest_path = source / "cases.json"
    manifest = json.loads(manifest_path.read_text())
    name = manifest["model"]
    output.mkdir(parents=True, exist_ok=True)
    results = [check_case(source, output, jar, name, case) for case in manifest["cases"]]
    all_matched = all(r["matched"] for r in results)
    summary = dict(model=name, model_sha256=digest(source / (name + ".tla")),
                   manifest_sha256=digest(manifest_path), tlc_sha256=TLC_SHA256,
                   all_matched=all_matched, results=results)
    (output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print(f"{name}: {sum(r['matched'] for r in results)}/{len(results)} expected results")
    for result in results:
        if not result["matched"]:
            print(f"Unexpected result: {result['id']}. See {result['log']}.")
    return 0 if all_matched else 1


if __name__ == "__main__":
    raise SystemExit(main())
