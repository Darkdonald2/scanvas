"""Swift string-literal tokenizer shared by extract.py (plan E4).

Finds every string literal in a Swift source (skipping comments), decodes escapes, and splits it into text
segments and interpolations. Multi-line (\"\"\") literals are returned too but flagged.
"""
import re

class Literal:
    def __init__(self, start, end, line, parts, multiline):
        self.start = start          # offset of the opening quote
        self.end = end              # offset just after the closing quote
        self.line = line            # 1-based line of the opening quote
        self.parts = parts          # list of ("text", str) / ("interp", expr_source)
        self.multiline = multiline

    @property
    def has_interp(self):
        return any(k == "interp" for k, _ in self.parts)

    def plain(self):
        return "".join(v if k == "text" else "\\(" + v + ")" for k, v in self.parts)

ESC = {"n": "\n", "t": "\t", "r": "\r", "0": "\0", "\"": "\"", "'": "'", "\\": "\\"}

def _scan_interp(src, i):
    """src[i] is just after '\\('. Returns (expr, index after the closing ')')."""
    depth = 1
    j = i
    while j < len(src):
        c = src[j]
        if c == '"':
            lit, j = _scan_literal(src, j)
            continue
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return src[i:j], j + 1
        j += 1
    raise ValueError("unterminated interpolation")

def _scan_literal(src, i):
    """src[i] == '"'. Returns (Literal-without-line, index after)."""
    multiline = src.startswith('"""', i)
    j = i + (3 if multiline else 1)
    parts = []
    buf = []
    while True:
        if j >= len(src):
            raise ValueError("unterminated string at %d" % i)
        c = src[j]
        if multiline and src.startswith('"""', j):
            j += 3
            break
        if not multiline and c == '"':
            j += 1
            break
        if c == "\\":
            n = src[j + 1]
            if n == "(":
                if buf:
                    parts.append(("text", "".join(buf)))
                    buf = []
                expr, j = _scan_interp(src, j + 2)
                parts.append(("interp", expr.strip()))
                continue
            if n == "u":
                m = re.match(r"\\u\{([0-9a-fA-F]+)\}", src[j:])
                buf.append(chr(int(m.group(1), 16)))
                j += len(m.group(0))
                continue
            if n == "\n" and multiline:
                j += 2
                continue
            buf.append(ESC.get(n, n))
            j += 2
            continue
        buf.append(c)
        j += 1
    if buf:
        parts.append(("text", "".join(buf)))
    return Literal(i, j, 0, parts, multiline), j

def literals(src):
    """All top-level string literals in src (literals nested inside interpolations are not returned)."""
    out = []
    i = 0
    n = len(src)
    while i < n:
        c = src[i]
        if src.startswith("//", i):
            k = src.find("\n", i)
            i = n if k < 0 else k
            continue
        if src.startswith("/*", i):
            depth = 0
            while i < n:
                if src.startswith("/*", i):
                    depth += 1
                    i += 2
                elif src.startswith("*/", i):
                    depth -= 1
                    i += 2
                    if depth == 0:
                        break
                else:
                    i += 1
            continue
        if c == '"':
            lit, j = _scan_literal(src, i)
            lit.line = src.count("\n", 0, i) + 1
            out.append(lit)
            i = j
            continue
        i += 1
    return out
