#!/usr/bin/env python3
"""Exercise native drags in an isolated WebKit composer on the release Mac."""
import argparse
from pathlib import Path
import subprocess
import sys


def check_drop(binary, label, flags, outcome, target_result):
    print(f"Checking {label}", flush=True)
    result = subprocess.run(
        [binary, "--held-drop-smoke", "--verify-receipt", *flags],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=25,
    )
    print(result.stdout, end="", flush=True)
    required = {
        f"PASS: {target_result}",
        f"PASS: sending peer received {outcome} for the matching native drop",
        "PASS: native drop completed",
    }
    if result.returncode or not required.issubset(result.stdout.splitlines()):
        raise SystemExit(f"Failed native drop check: {label}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="the signed NearClip.app to test")
    binary = parser.parse_args().app.resolve() / "Contents/MacOS/NearClip"
    attached = "web composer attached the original file after replacing its drop zone"
    cases = [
        ("delayed PNG to the other Mac", [], "appAccepted", attached),
        ("delayed PNG brought back from Finder", ["--return-hover"], "appAccepted", attached),
        ("returned PNG after the first drag ends", ["--return-hover", "--retire-hover"], "appAccepted", attached),
        ("declined PNG", ["--decline-target"], "appDeclined", "composer declined the file without attaching it"),
        ("cancelled PNG", ["--cancel-drag"], "unconfirmed", "hover ended without delivering the file"),
    ]
    for label, flags, outcome, target_result in cases:
        try:
            check_drop(binary, label, flags, outcome, target_result)
        except (OSError, subprocess.TimeoutExpired) as error:
            sys.exit(f"Failed native drop check ({label}): {error}")


if __name__ == "__main__":
    main()
