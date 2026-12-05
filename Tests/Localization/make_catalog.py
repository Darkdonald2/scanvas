#!/usr/bin/env python3
"""Plan E4: writes App/Resources/Localizable.xcstrings from the keys extract.py finds and the Arabic in ar.py.

Usage: python3 Tests/Localization/make_catalog.py
Deterministic (keys sorted, fixed formatting). Fails if a key found in the code has no Arabic (add it to ar.py, or to
KEEP_ENGLISH there with a reason), or if a translation no longer matches any key (stale), then runs check_catalog.py.
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import extract  # noqa: E402
import check_catalog  # noqa: E402
from ar import AR, KEEP_ENGLISH  # noqa: E402

OUT = os.path.join(extract.ROOT, "App", "Resources", "Localizable.xcstrings")


def main():
    keys, _, unresolved = extract.scan(False)
    if unresolved:
        for u in unresolved:
            print("UNRESOLVED %s:%d  %s" % u)
        sys.exit(1)
    missing = sorted(k for k in keys if k not in AR and k not in KEEP_ENGLISH)
    stale = sorted(k for k in AR if k not in keys)
    for k in missing:
        print("MISSING %r  (%s:%d)" % (k, keys[k][0][0], keys[k][0][1]))
    for k in stale:
        print("STALE   %r" % k)
    if missing or stale:
        sys.exit(1)
    strings = {}
    for k in sorted(keys):
        if k in KEEP_ENGLISH:
            continue
        strings[k] = {
            "extractionState": "manual",
            "localizations": {"ar": {"stringUnit": {"state": "translated", "value": AR[k]}}},
        }
    catalog = {"sourceLanguage": "en", "strings": strings, "version": "1.0"}
    text = json.dumps(catalog, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    with open(OUT, "w", encoding="utf-8") as fh:
        fh.write(text)
    problems, count = check_catalog.check(OUT)
    for p in problems:
        print("ERROR " + p)
    if problems:
        sys.exit(1)
    print("wrote %s: %d keys translated, %d kept in English on purpose" % (os.path.relpath(OUT, extract.ROOT), count,
                                                                         len([k for k in keys if k in KEEP_ENGLISH])))


if __name__ == "__main__":
    main()
