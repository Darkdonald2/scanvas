#!/usr/bin/env python3
"""Checks the reference E57 writer (e57_reference.py) against independent E57 readers.

Not run in CI. Needs numpy and the readers:
    pip install pye57 e57 pymeshlab
  * pye57      : Python binding of libE57Format (the ASTM reference library's maintained fork)
  * e57        : Python binding of the Rust crate "e57" (an independent implementation, no libE57Format)
  * pymeshlab  : MeshLab's E57 importer (its own bundled libE57Format 3.1.1); optional, skipped if absent

Usage: python verify.py [output folder]
Writes every test cloud from e57_reference.test_cases(), reads it back with each reader and checks: point count,
coordinates (exact: they are float32 values stored as doubles), colours, recordCount, cartesianBounds (within the
1 micrometre rounding of the bounds text), GUID and name. Then flips one byte in a file and checks that the
readers reject it (proving the readers really check the CRC pages). Exits non-zero on any failure.
"""
import io
import os
import sys
import contextlib
import tempfile

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import e57_reference as ref  # noqa: E402

failures = []


def check(cond, what):
    if not cond:
        failures.append(what)
        print("  FAIL:", what)


def expected(case):
    name, count, seed, shift, scene = case
    pts = list(ref.test_points(count, seed, shift))
    xyz = np.array([p[:3] for p in pts], dtype=np.float64).reshape(-1, 3)
    rgb = np.array([p[3:] for p in pts], dtype=np.int64).reshape(-1, 3)
    return xyz, rgb


def check_pye57(path, case, xyz, rgb):
    import pye57
    name, count, seed, shift, scene = case
    e = pye57.E57(path)  # default checksum policy: every page's CRC is checked
    check(e.scan_count == 1, "pye57 scan count")
    scan = e.data3d[0]
    check(scan["points"].childCount() == count, "pye57 recordCount")
    check(scan["guid"].value() == ref.SCAN_GUID, "pye57 scan guid")
    check(scan["name"].value() == scene, "pye57 name")
    check(e.root["guid"].value() == ref.FILE_GUID, "pye57 file guid")
    check(e.root["formatName"].value() == "ASTM E57 3D Imaging Data File", "pye57 formatName")
    if count > 0:
        raw = e.read_scan_raw(0)
        got = np.stack([raw["cartesianX"], raw["cartesianY"], raw["cartesianZ"]], axis=1)
        check(got.shape == xyz.shape and np.array_equal(got, xyz), "pye57 coordinates")
        col = np.stack([raw["colorRed"], raw["colorGreen"], raw["colorBlue"]], axis=1).astype(np.int64)
        check(np.array_equal(col, rgb), "pye57 colours")
        b = scan["cartesianBounds"]
        lo = xyz.min(axis=0)
        hi = xyz.max(axis=0)
        for k, a in enumerate("xyz"):
            mn = b[a + "Minimum"].value()
            mx = b[a + "Maximum"].value()
            check(mn <= lo[k] and lo[k] - mn <= 1.0000001e-6, "pye57 %sMinimum %r vs %r" % (a, mn, lo[k]))
            check(mx >= hi[k] and mx - hi[k] <= 1.0000001e-6, "pye57 %sMaximum %r vs %r" % (a, mx, hi[k]))
        h = e.get_header(0)
        check(h.point_count == count, "pye57 header point_count")
        # read_scan converts with the pose (none: identity) and colours
        s = e.read_scan(0, colors=True, ignore_missing_fields=True)
        check(np.array_equal(np.stack([s["cartesianX"], s["cartesianY"], s["cartesianZ"]], axis=1), xyz),
              "pye57 read_scan coordinates")
    e.close()


def check_rust(path, case, xyz, rgb):
    import e57
    name, count, seed, shift, scene = case
    xml = e57.raw_xml(path)
    check(ref.SCAN_GUID in xml and 'recordCount="%d"' % count in xml, "e57(rust) xml")
    if count == 0:
        try:
            r = e57.read_points(path)
            check(r.points.shape[0] == 0, "e57(rust) empty point count")
        except Exception as ex:  # report, the empty case is judged separately
            check(False, "e57(rust) empty file: %r" % ex)
        return
    r = e57.read_points(path)
    check(r.points.shape == xyz.shape and np.array_equal(r.points, xyz), "e57(rust) coordinates")
    col = np.rint(np.asarray(r.color, dtype=np.float64) * 255.0).astype(np.int64)
    check(np.array_equal(col, rgb), "e57(rust) colours")


def check_meshlab(path, case, xyz, rgb):
    try:
        import pymeshlab
    except ImportError:
        print("  (pymeshlab not installed: skipped)")
        return
    name, count, seed, shift, scene = case
    ms = pymeshlab.MeshSet()
    if count == 0:
        try:
            ms.load_new_mesh(path)
            check(ms.current_mesh().vertex_number() == 0, "meshlab empty count")
        except Exception as ex:
            print("  meshlab on the empty file: %s" % str(ex).strip().splitlines()[0])
        return
    ms.load_new_mesh(path)
    m = ms.current_mesh()
    check(m.vertex_number() == count, "meshlab count %d" % m.vertex_number())
    v = m.vertex_matrix()
    # MeshLab keeps coordinates as float32 (Scalarm) here; the test values are exact float32 numbers.
    check(np.array_equal(v.astype(np.float64), xyz), "meshlab coordinates")
    if m.has_vertex_color():
        c = np.rint(m.vertex_color_matrix()[:, :3] * 255.0).astype(np.int64)
        check(np.array_equal(c, rgb), "meshlab colours")
    else:
        check(False, "meshlab: no vertex colours")


def corrupted_is_rejected(path, tmp):
    import pye57
    import e57
    bad = os.path.join(tmp, "corrupt.e57")
    with open(path, "rb") as f:
        data = bytearray(f.read())
    data[3000] ^= 0x01  # a coordinate byte in page 2
    with open(bad, "wb") as f:
        f.write(data)
    try:
        e = pye57.E57(bad)
        e.read_scan_raw(0)
        check(False, "pye57 accepted a file with a bad CRC")
    except Exception as ex:
        print("  pye57 rejects a flipped byte: %s" % str(ex).splitlines()[0][:100])
    try:
        e57.read_points(bad)
        check(False, "e57(rust) accepted a file with a bad CRC")
    except BaseException as ex:  # the binding raises a pyo3 PanicException (a BaseException)
        print("  e57(rust) rejects a flipped byte: %s" % str(ex).splitlines()[0][:100])


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else tempfile.mkdtemp()
    os.makedirs(out, exist_ok=True)
    for case in ref.test_cases():
        path = os.path.join(out, case[0] + ".e57")
        ref.write_case(path, case)
        h, n = ref.fnv1a64(path)
        print("%s: %d points, %d bytes, FNV-1a 0x%016X" % (case[0], case[1], n, h))
        xyz, rgb = expected(case)
        for reader in (check_pye57, check_rust, check_meshlab):
            before = len(failures)
            err = io.StringIO()
            try:
                with contextlib.redirect_stderr(err):
                    reader(path, case, xyz, rgb)
            except BaseException as ex:
                check(False, "%s raised %r" % (reader.__name__, ex))
            if err.getvalue().strip():
                print("  %s wrote to stderr: %s" % (reader.__name__, err.getvalue().strip()[:300]))
            if len(failures) == before:
                print("  %s: ok" % reader.__name__)
    corrupted_is_rejected(os.path.join(out, "thousand.e57"), out)
    if failures:
        print("%d FAILURES" % len(failures))
        sys.exit(1)
    print("All readers agree with the reference writer.")


if __name__ == "__main__":
    main()
