#!/usr/bin/env python3
"""Plan E4: checks App/Resources/Localizable.xcstrings (run in CI before the build; fails with exit 1).

- well-formed JSON, sourceLanguage "en", every entry has an Arabic stringUnit with a non-empty value;
- every Arabic value has exactly the same format specifiers as its key (%@, %lld, %%, …; the Arabic may number
  them, %2$@, when the order changes) and no stray "%". A key whose own "%" is not a specifier (plain text such as
  "2 % open") must have no "%" in its Arabic value at all, since the value could then be read as a format.
Usage: python3 Tests/Localization/check_catalog.py [path]
"""
import json
import os
import re
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
DEFAULT = os.path.join(ROOT, "App", "Resources", "Localizable.xcstrings")

TOKEN = re.compile(r"%(?:(\d+)\$)?[-+#0]*\d*(?:\.\d+)?(?:hh|h|ll|l|q|z|t|j|L)?([@dDiuUxXoOfFeEgGcCsSpaA])|%%")


def tokens(text):
    """(specifiers by position, number of %%, stray %?) for a format string."""
    specs = {}
    pct = 0
    nxt = 1
    stray = False
    covered = set()
    for m in TOKEN.finditer(text):
        covered.update(range(m.start(), m.end()))
        if m.group(0) == "%%":
            pct += 1
            continue
        whole = m.group(0)
        if m.group(1):
            pos = int(m.group(1))
            whole = "%" + whole[len(m.group(1)) + 2:]
        else:
            pos = nxt
            nxt += 1
        specs[pos] = whole
    for i, c in enumerate(text):
        if c == "%" and i not in covered:
            stray = True
    return specs, pct, stray


def check(path):
    problems = []
    try:
        data = json.load(open(path, encoding="utf-8"))
    except Exception as e:  # noqa: BLE001
        return ["not valid JSON: %s" % e], 0
    if data.get("sourceLanguage") != "en":
        problems.append("sourceLanguage is not \"en\"")
    strings = data.get("strings")
    if not isinstance(strings, dict) or not strings:
        return problems + ["no strings"], 0
    for key, entry in strings.items():
        try:
            unit = entry["localizations"]["ar"]["stringUnit"]
            value = unit["value"]
            state = unit["state"]
        except (KeyError, TypeError):
            problems.append("%r: no Arabic stringUnit" % key)
            continue
        if state != "translated" or not value.strip():
            problems.append("%r: Arabic state %r or empty value" % (key, state))
            continue
        k_specs, k_pct, k_stray = tokens(key)
        v_specs, v_pct, v_stray = tokens(value)
        if k_stray:
            if "%" in value:
                problems.append("%r: the key's %% is plain text, so the Arabic must not contain %%: %r" % (key, value))
            continue
        if v_stray:
            problems.append("%r: stray %% in the Arabic: %r" % (key, value))
        if k_specs != v_specs:
            problems.append("%r: format specifiers differ: key %s, Arabic %s (%r)" % (key, k_specs, v_specs, value))
        if k_pct != v_pct:
            problems.append("%r: %%%% count differs (%d vs %d): %r" % (key, k_pct, v_pct, value))
    return problems, len(strings)


def check_infoplist():
    """en.lproj/InfoPlist.strings must repeat project.yml's usage texts exactly; ar.lproj must have the same keys."""
    problems = []
    res = os.path.join(ROOT, "App", "Resources")
    pair = re.compile(r'^"(\w+)" = "(.*)";$', re.M)
    yml = open(os.path.join(ROOT, "project.yml"), encoding="utf-8").read()
    en = dict(pair.findall(open(os.path.join(res, "en.lproj", "InfoPlist.strings"), encoding="utf-8").read()))
    ar = dict(pair.findall(open(os.path.join(res, "ar.lproj", "InfoPlist.strings"), encoding="utf-8").read()))
    for key in sorted(set(re.findall(r"^\s+(NS\w+UsageDescription):", yml, flags=re.M))):
        m = re.search(r"^\s+%s: (.*)$" % key, yml, flags=re.M)
        if en.get(key) != m.group(1).strip():
            problems.append("en.lproj/InfoPlist.strings %s differs from project.yml" % key)
        if not ar.get(key, "").strip():
            problems.append("ar.lproj/InfoPlist.strings has no %s" % key)
    return problems


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else DEFAULT
    problems, count = check(path)
    if len(sys.argv) <= 1:
        problems += check_infoplist()
    for p in problems:
        print("ERROR " + p)
    if problems:
        print("%d problem(s) in %s" % (len(problems), path))
        sys.exit(1)
    print("Localizable.xcstrings: %d keys, every Arabic value well-formed with the same format specifiers" % count)
    if len(sys.argv) <= 1:
        print("InfoPlist.strings: English matches project.yml, Arabic has every usage text")


if __name__ == "__main__":
    main()
