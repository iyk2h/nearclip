#!/usr/bin/env python3
"""Verify localization key parity, format specifiers, and plist/strings syntax."""
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]


def unescape_strings_literal(s: str) -> str:
    return (
        s.replace(r"\"", '"')
        .replace(r"\\", "\\")
        .replace(r"\n", "\n")
        .replace(r"\t", "\t")
    )


def parse_strings(path: pathlib.Path) -> dict[str, str]:
    text = path.read_text(encoding="utf-8")
    pattern = re.compile(r'"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;')
    entries: dict[str, str] = {}
    for m in pattern.finditer(text):
        key = unescape_strings_literal(m.group(1))
        val = unescape_strings_literal(m.group(2))
        entries[key] = val
    return entries


def extract_ui_keys() -> set[str]:
    keys: set[str] = set()
    # Match ui("...") single-line string literals used in Sources/*.swift
    pattern = re.compile(r'\bui\(\s*"((?:[^"\\]|\\.)*)"')
    # Also capture dynamic ui(enabled ? "Connected · %1$@" : "Paused · %1$@") and InputSharingStatus cases
    ternary_pat = re.compile(r'\bui\(\s*[^")]+\?\s*"((?:[^"\\]|\\.)*)"\s*:\s*"((?:[^"\\]|\\.)*)"')
    status_pat = re.compile(r'enum\s+InputSharingStatus\s*:\s*String\s*\{(.*?)\n\}', re.DOTALL)
    case_lit = re.compile(r'=\s*"((?:[^"\\]|\\.)*)"')
    for swift in sorted((ROOT / "Sources").glob("*.swift")):
        content = swift.read_text(encoding="utf-8")
        for m in pattern.finditer(content):
            keys.add(unescape_strings_literal(m.group(1)))
        for m in ternary_pat.finditer(content):
            keys.add(unescape_strings_literal(m.group(1)))
            keys.add(unescape_strings_literal(m.group(2)))
        if swift.name == "ConnectionHealth.swift":
            sm = status_pat.search(content)
            if sm:
                for cm in case_lit.finditer(sm.group(1)):
                    keys.add(unescape_strings_literal(cm.group(1)))
    return keys


def extract_objc_keys() -> set[str]:
    keys: set[str] = set()
    pattern = re.compile(r'NSLocalizedString\(\s*@"((?:[^"\\]|\\.)*)"')
    for mfile in sorted((ROOT / "Helpers").glob("*.m")):
        content = mfile.read_text(encoding="utf-8")
        for m in pattern.finditer(content):
            keys.add(unescape_strings_literal(m.group(1)))
    return keys


def format_tokens(s: str) -> list[str]:
    return sorted(re.findall(r"%(?:\d+\$)?[@dufx]", s))


def check_pair(label: str, code_keys: set[str], strings_path: pathlib.Path) -> list[str]:
    errors: list[str] = []
    entries = parse_strings(strings_path)
    table_keys = set(entries.keys())
    missing = sorted(code_keys - table_keys)
    orphan = sorted(table_keys - code_keys)
    if missing:
        errors.append(f"[{label}] Missing translations ({len(missing)}): {missing[:10]}")
    if orphan:
        errors.append(f"[{label}] Orphan keys ({len(orphan)}): {orphan[:10]}")
    for k in sorted(code_keys & table_keys):
        if format_tokens(k) != format_tokens(entries[k]):
            errors.append(f"[{label}] Format mismatch for {k!r}: {format_tokens(k)} != {format_tokens(entries[k])}")
    return errors


def main() -> None:
    plists = [
        ROOT / "Info.plist",
        ROOT / "Helpers/NearClipUpdater-selfsigned.entitlements",
        *sorted(ROOT.glob("Resources/*.lproj/*.strings")),
        *sorted(ROOT.glob("Helpers/*.lproj/*.strings")),
    ]
    for p in plists:
        res = subprocess.run(["plutil", "-lint", "-s", str(p)], capture_output=True, text=True)
        if res.returncode != 0:
            raise SystemExit(f"plutil -lint failed for {p}: {res.stdout}{res.stderr}")

    errors = []
    errors.extend(check_pair("MainApp ko.lproj", extract_ui_keys(), ROOT / "Resources/ko.lproj/Localizable.strings"))
    errors.extend(check_pair("Updater ko.lproj", extract_objc_keys(), ROOT / "Helpers/ko.lproj/Localizable.strings"))
    if errors:
        for e in errors:
            print("FAIL:", e, file=sys.stderr)
        sys.exit(1)
    print(
        f"PASS: localization & plist check OK "
        f"(main={len(extract_ui_keys())} keys, updater={len(extract_objc_keys())} keys, 0 missing, 0 orphans)."
    )


if __name__ == "__main__":
    main()
