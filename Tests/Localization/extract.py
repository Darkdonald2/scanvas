#!/usr/bin/env python3
"""Plan E4: finds the user-facing strings of the iPhone app that the String Catalog must translate.

Usage: python3 Tests/Localization/extract.py [--other] [--json out.json]

Scans App/Sources/**/*.swift for
  (a) string literals passed where SwiftUI takes a LocalizedStringKey (Text("…"), Button("…"), Label("…", …),
      .navigationTitle("…"), …): SwiftUI looks these up in Localizable by itself;
  (b) literals wrapped in String(localized: "…") or NSLocalizedString("…", comment: …) in the sources.
Interpolations become format specifiers (Int %lld, String %@, Double %lf, Float %f, Text/Image/FormatStyle %@,
`specifier: "…"` as given), using the declared type of the interpolated expression where it can be found;
the rest are resolved in MANUAL below or reported as UNRESOLVED (the run then fails).
With --other it also lists every remaining literal (for review: which ones reach the screen).
"""
import glob
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import swiftstrings  # noqa: E402

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
SRC = os.path.join(ROOT, "App", "Sources")

# Calls whose first unlabelled argument is a LocalizedStringKey when it is a literal.
LSK_FIRST = {
    "Text", "Label", "Button", "Toggle", "Picker", "Section", "TextField", "SecureField", "Menu", "LabeledContent",
    "Link", "Stepper", "DisclosureGroup", "ProgressView", "ContentUnavailableView", "ShareLink", "NavigationLink",
    "GroupBox", "ColorPicker", "DatePicker", "Tab",
    ".navigationTitle", ".alert", ".confirmationDialog", ".help", ".accessibilityLabel", ".accessibilityHint",
    ".navigationBarTitle",
}
# Labelled arguments that are a LocalizedStringKey for a literal.
LSK_LABELLED = {(".searchable", "prompt")}
# The app's own views and helpers whose parameter is a LocalizedStringKey: (file suffix, call, label or index).
LSK_CUSTOM = set()
DYNAMIC_KEYS = []
try:
    from custom_views import LSK_CUSTOM, DYNAMIC_KEYS  # noqa: F811,E402
except ImportError:
    pass
# Wrapped by hand in the sources: the first argument is looked up in Localizable.
WRAP_FIRST = {("String", "localized"), ("NSLocalizedString", None)}

SPEC_OF_TYPE = {
    "Int": "%lld", "Int64": "%lld", "Int32": "%d", "Int16": "%hd", "UInt": "%llu", "UInt64": "%llu",
    "UInt32": "%u", "String": "%@", "Substring": "%@", "Double": "%lf", "CGFloat": "%lf", "Float": "%f",
    "TimeInterval": "%lf", "Text": "%@", "Image": "%@",
}

# Interpolations the type search cannot settle, resolved by reading the code: (file suffix, expression) -> spec.
MANUAL = {}
try:
    from manual_interp import MANUAL  # noqa: F401,E402
except ImportError:
    pass


def code_mask(src, lits):
    """src with every literal and comment replaced by spaces (same length), for bracket matching."""
    chars = list(src)
    for lit in lits:
        for k in range(lit.start, lit.end):
            if chars[k] != "\n":
                chars[k] = " "
    out = "".join(chars)
    out = re.sub(r"//[^\n]*", lambda m: " " * len(m.group(0)), out)
    out = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), out, flags=re.S)
    return out


class Frame:
    def __init__(self, kind, pos, name):
        self.kind = kind
        self.pos = pos
        self.name = name
        self.last_sep = pos   # index of '(' or the last top-level ','
        self.argn = 0


def contexts(src, lits, mask):
    """For each literal: (frame name, argument index, argument label, text before it in the argument, text after)."""
    starts = {lit.start: lit for lit in lits}
    stack = []
    res = {}
    i = 0
    n = len(src)
    while i < n:
        if i in starts:
            lit = starts[i]
            top = stack[-1] if stack else None
            if top is not None and top.kind == "(":
                before = mask[top.last_sep + 1:lit.start].strip()
                # the rest of this argument
                depth = 0
                j = lit.end
                while j < n:
                    c = mask[j]
                    if c in "([{":
                        depth += 1
                    elif c in ")]}":
                        if depth == 0:
                            break
                        depth -= 1
                    elif c == "," and depth == 0:
                        break
                    j += 1
                after = src[lit.end:j].strip()
                before_src = src[top.last_sep + 1:lit.start].strip()
                res[lit.start] = (top.name, top.argn, before, after, before_src)
            else:
                res[lit.start] = (None, 0, "", "", "")
            i = lit.end
            continue
        c = mask[i]
        if c in "([{":
            name = None
            if c == "(":
                m = re.search(r"(\.?[A-Za-z_][A-Za-z0-9_]*)\s*$", mask[max(0, i - 80):i])
                name = m.group(1) if m else None
            stack.append(Frame(c, i, name))
        elif c in ")]}":
            if stack:
                stack.pop()
        elif c == "," and stack:
            stack[-1].last_sep = i
            stack[-1].argn += 1
        i += 1
    return res


TYPE_DECL = {}


def build_type_index(files):
    """name -> set of declared types (var/let name: Type, func name(...) -> Type, var name: Type {)."""
    idx = {}
    for f in files:
        s = open(f, encoding="utf-8").read()
        for m in re.finditer(r"\b(?:var|let)\s+([A-Za-z_]\w*)\s*:\s*([A-Za-z_][\w.]*\??)", s):
            idx.setdefault(m.group(1), set()).add(m.group(2).rstrip("?"))
        for m in re.finditer(r"\bfunc\s+([A-Za-z_]\w*)\s*(?:<[^>]*>)?\([^)]*\)\s*(?:throws\s*)?->\s*([A-Za-z_][\w.]*)", s):
            idx.setdefault(m.group(1) + "()", set()).add(m.group(2))
        for m in re.finditer(r"\b(?:var|let)\s+([A-Za-z_]\w*)\s*=\s*(\d+)\s*$", s, flags=re.M):
            idx.setdefault(m.group(1), set()).add("Int")
        # function parameters: (label name: Type
        for m in re.finditer(r"[(,]\s*(?:_\s+|[A-Za-z_]\w*\s+)?([A-Za-z_]\w*)\s*:\s*([A-Za-z_][\w.]*)", s):
            idx.setdefault(m.group(1), set()).add(m.group(2))
    return idx


def local_type(src, before_pos, name):
    """The nearest declaration of `name` above before_pos in this file."""
    region = src[:before_pos]
    pats = [
        r"\b(?:var|let)\s+%s\s*:\s*([A-Za-z_][\w.]*)" % re.escape(name),
        r"\b(?:var|let)\s+%s\s*=\s*(\d+)\b(?!\.)" % re.escape(name),
        r"\b(?:var|let)\s+%s\s*=\s*\"" % re.escape(name),
        r"\b(?:var|let)\s+%s\s*=\s*(\w+)\.count\b" % re.escape(name),
        r"\b(?:var|let)\s+%s\s*=\s*(?:Int|Double|Float|String)\(" % re.escape(name),
    ]
    # loop counters: for (i, x) in ….enumerated(), for i in 0..<n, for i in ….indices
    loop = [
        r"\bfor\s+\(\s*%s\s*,[^)]*\)\s+in\s+[^{]*\.enumerated\(\)" % re.escape(name),
        r"\bfor\s+%s\s+in\s+(?:\d+|[\w.]+)\s*\.\.[.<]" % re.escape(name),
        r"\bfor\s+%s\s+in\s+[\w.]+\.indices\b" % re.escape(name),
        r"\b(?:var|let)\s+%s\s*=\s*[^\n]*\.count\s*$" % re.escape(name),
    ]
    best = None
    for p in loop:
        for m in re.finditer(p, region, flags=re.M):
            if best is None or m.start() > best[0]:
                best = (m.start(), "Int")
    for k, p in enumerate(pats):
        for m in re.finditer(p, region):
            if best is None or m.start() > best[0]:
                if k == 0:
                    t = m.group(1)
                elif k == 1 or k == 3:
                    t = "Int"
                elif k == 2:
                    t = "String"
                else:
                    t = re.search(r"(Int|Double|Float|String)\($", m.group(0)).group(1)
                best = (m.start(), t)
    return best[1] if best else None


def spec_for(expr, src, pos, tindex, fname):
    key = (fname, expr)
    for (fs, e), sp in MANUAL.items():
        if e == expr and fname.endswith(fs):
            return sp, "manual"
    m = re.search(r",\s*specifier:\s*\"([^\"]+)\"\s*$", expr)
    if m:
        return m.group(1), "specifier"
    if re.search(r",\s*format:", expr) or re.search(r"\.formatted\(", expr):
        return "%@", "format"
    if re.search(r"\?\?\s*\"", expr):
        return "%@", "?? \"\""
    if re.search(r"\.localizedDescription$", expr):
        return "%@", "localizedDescription"
    if re.search(r"\.statusCode$", expr):
        return "%lld", "HTTP status Int"
    m = re.match(r"^(.+?)\s*[-+*/]\s*\d+$", expr)
    if m:
        sp, how = spec_for(m.group(1).strip(), src, pos, tindex, fname)
        if sp in ("%lld", "%d"):
            return sp, "integer arithmetic on " + how
    if re.match(r"^units\.(length|area|volume|fall|gradient|diameter)\(", expr):
        return "%@", "units text"
    if re.match(r"^(Text|Image)\(", expr):
        return "%@", "view"
    if re.search(r"\.count$", expr):
        return "%lld", ".count"
    if re.match(r"^String\(", expr):
        return "%@", "String()"
    if re.match(r"^Int\(", expr):
        return "%lld", "Int()"
    m = re.match(r"^(?:[\w.]+\.)?([A-Za-z_]\w*)$", expr)
    call = re.match(r"^(?:[\w.]+\.)?([A-Za-z_]\w*)\([^()]*\)$", expr)
    names = []
    if m:
        lt = local_type(src, pos, m.group(1)) if "." not in expr else None
        if lt in SPEC_OF_TYPE:
            return SPEC_OF_TYPE[lt], "local " + lt
        names.append(m.group(1))
    elif call:
        names.append(call.group(1) + "()")
    for nm in names:
        types = tindex.get(nm, set())
        specs = {SPEC_OF_TYPE.get(t) for t in types}
        if len(types) >= 1 and len(specs) == 1 and None not in specs:
            return specs.pop(), "decl " + "/".join(sorted(types))
    return None, "unresolved"


def key_of(lit, src, tindex, fname, unresolved, for_lsk):
    """The catalog key: text with % doubled where the literal is a format, interpolations as specifiers."""
    if not lit.has_interp:
        return lit.parts[0][1] if lit.parts else ""
    out = []
    for k, v in lit.parts:
        if k == "text":
            out.append(v.replace("%", "%%"))
        else:
            sp, how = spec_for(v, src, lit.start, tindex, fname)
            if sp is None:
                unresolved.append((fname, lit.line, v))
                out.append("%@")
            else:
                out.append(sp)
    return "".join(out)


def classify(name, argn, before, after, before_src, rel):
    """'lsk', 'wrap' or None."""
    if name is None:
        return None
    label = None
    lm = re.match(r"^([A-Za-z_]\w*)\s*:", before)
    if lm:
        label = lm.group(1)
    rest = before[lm.end():].strip() if lm else before
    if (name, label) in WRAP_FIRST and argn == 0:
        return "wrap" if rest == "" and after == "" else None
    lsk = (name in LSK_FIRST and argn == 0 and label is None) or (name, label) in LSK_LABELLED
    for fs, cname, pos in LSK_CUSTOM:
        if rel.endswith(fs) and cname == name and (pos == label or pos == argn and label is None):
            lsk = True
    if not lsk:
        return None
    if rest == "" and after == "":
        return "lsk"
    # cond ? "a" : "b": SwiftUI takes LocalizedStringKey only when both branches are literals.
    if rest.endswith("?") and re.match(r'^:\s*"(?:[^"\\]|\\.)*"$', after):
        return "lsk"
    if rest.endswith(":") and "?" in rest and after == "" and re.search(r'"\s*:$', before_src):
        return "lsk"
    return None


def scan(with_other=False):
    files = sorted(glob.glob(os.path.join(SRC, "**", "*.swift"), recursive=True))
    tindex = build_type_index(files)
    keys = {}        # key -> list of (file, line, how)
    other = []
    unresolved = []
    for f in files:
        rel = os.path.relpath(f, ROOT)
        src = open(f, encoding="utf-8").read()
        lits = swiftstrings.literals(src)
        mask = code_mask(src, lits)
        ctx = contexts(src, lits, mask)
        for lit in lits:
            name, argn, before, after, before_src = ctx[lit.start]
            how = classify(name, argn, before, after, before_src, rel)
            if how is None:
                if with_other:
                    other.append((rel, lit.line, name, before[-30:], lit.plain(), after[:40]))
                continue
            if lit.multiline:
                unresolved.append((rel, lit.line, "multi-line literal"))
                continue
            k = key_of(lit, src, tindex, rel, unresolved, how == "lsk")
            if not re.search(r"[A-Za-z]", re.sub(r"%(\d+\$)?[-+#0]*\d*(\.\d+)?(ll|l|h)?[@dfu]", "", k)):
                continue   # numbers, symbols and placeholders only: nothing to translate
            keys.setdefault(k, []).append((rel, lit.line, how))
    for fs, text, derived in DYNAMIC_KEYS:
        path = os.path.join(SRC, fs)
        if not derived:
            lits = swiftstrings.literals(open(path, encoding="utf-8").read())
            if not any(not l.has_interp and l.plain() == text for l in lits):
                unresolved.append((os.path.join("App/Sources", fs), 0, "dynamic key not found: %r" % text))
                continue
        keys.setdefault(text, []).append((os.path.join("App/Sources", fs), 0, "dynamic"))
    return keys, other, unresolved


def main():
    with_other = "--other" in sys.argv
    keys, other, unresolved = scan(with_other)
    if "--json" in sys.argv:
        out = sys.argv[sys.argv.index("--json") + 1]
        with open(out, "w", encoding="utf-8") as fh:
            json.dump({k: v for k, v in sorted(keys.items())}, fh, ensure_ascii=False, indent=1)
    if "--list" in sys.argv:
        for k in sorted(keys):
            locs = ", ".join("%s:%d" % (f, l) for f, l, _ in keys[k][:3])
            print("%-6s %r  [%s]" % (keys[k][0][2], k, locs))
    if with_other:
        for o in other:
            print("OTHER %s:%d  %s | %s | %r | %s" % o)
    lsk = sum(1 for v in keys.values() if any(h == "lsk" for _, _, h in v))
    wrap = sum(1 for v in keys.values() if not any(h == "lsk" for _, _, h in v) and any(h == "wrap" for _, _, h in v))
    dyn = sum(1 for v in keys.values() if all(h == "dynamic" for _, _, h in v))
    sites = sum(len(v) for v in keys.values())
    print("keys: %d (literal in SwiftUI: %d, wrapped in the code: %d, looked up by value only: %d), sites: %d"
          % (len(keys), lsk, wrap, dyn, sites))
    for u in unresolved:
        print("UNRESOLVED %s:%d  %s" % u)
    if unresolved:
        sys.exit(1)


if __name__ == "__main__":
    main()
