#!/usr/bin/env python3
"""Static checks for the CodeBuild buildspecs.

For every ci/buildspecs/*.yaml:
  * the file parses as YAML and has version 0.2 and a phases block,
  * every command block passes `bash -n`,
  * every embedded `python3 - <<'PY'` heredoc compiles.

Exit code 0 when everything passes, 1 otherwise.
"""
from __future__ import annotations

import glob
import os
import re
import shutil
import subprocess
import sys
import tempfile

import yaml

HEREDOC = re.compile(r"python3 - <<'PY'[^\n]*\n(.*?)\n\s*PY\n", re.S)


def check_file(path: str, bash: str) -> list[str]:
    errors: list[str] = []
    with open(path, encoding="utf-8") as fh:
        doc = yaml.safe_load(fh)

    if str(doc.get("version")) != "0.2":
        errors.append(f"{path}: version must be 0.2")
    phases = doc.get("phases") or {}
    if not phases:
        errors.append(f"{path}: no phases")

    for phase, body in phases.items():
        for i, cmd in enumerate(body.get("commands") or []):
            with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False, newline="\n", encoding="utf-8") as sh:
                sh.write(cmd)
            try:
                res = subprocess.run([bash, "-n", sh.name], capture_output=True, text=True)
                if res.returncode != 0:
                    errors.append(f"{path}: {phase}[{i}] bash syntax: {res.stderr.strip()}")
            finally:
                os.unlink(sh.name)

            for n, match in enumerate(HEREDOC.finditer(cmd)):
                try:
                    compile(match.group(1), f"{path}:{phase}[{i}]:py{n}", "exec")
                except SyntaxError as exc:
                    errors.append(f"{path}: {phase}[{i}] embedded python: {exc}")
    return errors


def main() -> int:
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    files = sorted(glob.glob(os.path.join(root, "ci", "buildspecs", "*.yaml")))
    bash = shutil.which("bash")
    if not files:
        print("no buildspecs found", file=sys.stderr)
        return 1
    if not bash:
        print("bash not found on PATH", file=sys.stderr)
        return 1

    errors: list[str] = []
    for f in files:
        errors.extend(check_file(f, bash))
        print(f"checked {os.path.relpath(f, root)}")

    for e in errors:
        print(f"ERROR {e}", file=sys.stderr)
    print("OK" if not errors else f"{len(errors)} error(s)")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
