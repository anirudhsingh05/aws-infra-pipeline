#!/usr/bin/env python3
"""Static checks for the CodeBuild buildspecs and the scripts they run.

For every ci/buildspecs/*.yaml:
  * the file parses as YAML and has version 0.2 and a phases block,
  * every command block passes `bash -n`,
  * every `bash ci/scripts/<name>.sh` it calls exists.
For every ci/scripts/*.sh:
  * LF line endings (bash rejects CRLF),
  * `bash -n`,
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

HEREDOC = re.compile(r"python3 - [^\n]*<<'PY'[^\n]*\n(.*?)\n\s*PY\s*\n", re.S)
SCRIPT_CALL = re.compile(r"bash (ci/scripts/[\w.-]+\.sh)")


def bash_syntax(bash: str, path: str) -> str | None:
    res = subprocess.run([bash, "-n", path], capture_output=True, text=True)
    return None if res.returncode == 0 else res.stderr.strip()


def check_buildspec(path: str, root: str, bash: str) -> list[str]:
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
                err = bash_syntax(bash, sh.name)
                if err:
                    errors.append(f"{path}: {phase}[{i}] bash syntax: {err}")
            finally:
                os.unlink(sh.name)
            for script in SCRIPT_CALL.findall(cmd):
                if not os.path.isfile(os.path.join(root, script)):
                    errors.append(f"{path}: {phase}[{i}] calls missing script {script}")
    return errors


def check_script(path: str, bash: str) -> list[str]:
    errors: list[str] = []
    with open(path, "rb") as fh:
        raw = fh.read()
    if b"\r\n" in raw:
        errors.append(f"{path}: CRLF line endings")
    err = bash_syntax(bash, path)
    if err:
        errors.append(f"{path}: bash syntax: {err}")
    for n, match in enumerate(HEREDOC.finditer(raw.decode("utf-8"))):
        try:
            compile(match.group(1), f"{path}:py{n}", "exec")
        except SyntaxError as exc:
            errors.append(f"{path}: embedded python: {exc}")
    return errors


def main() -> int:
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    specs = sorted(glob.glob(os.path.join(root, "ci", "buildspecs", "*.yaml")))
    scripts = sorted(glob.glob(os.path.join(root, "ci", "scripts", "*.sh")))
    bash = shutil.which("bash")
    if not specs or not scripts:
        print("no buildspecs or scripts found", file=sys.stderr)
        return 1
    if not bash:
        print("bash not found on PATH", file=sys.stderr)
        return 1

    errors: list[str] = []
    for f in specs:
        errors.extend(check_buildspec(f, root, bash))
        print(f"checked {os.path.relpath(f, root)}")
    for f in scripts:
        errors.extend(check_script(f, bash))
        print(f"checked {os.path.relpath(f, root)}")

    for e in errors:
        print(f"ERROR {e}", file=sys.stderr)
    print("OK" if not errors else f"{len(errors)} error(s)")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
