#!/usr/bin/env python3
"""Reference E57 point-cloud writer (ASTM E2807), Python standard library only.

This is the writer that independent E57 readers checked (see verify.py). App/Sources/Export/E57Writer.swift is a
line-for-line port of it, and Tests/E57/main.swift proves the Swift port writes byte-for-byte the same files by
comparing FNV-1a 64 hashes with the ones this file prints (`python3 e57_reference.py hashes`).

What is written (the minimal single-scan form):
  * 48-byte file header: "ASTM-E57", version 1.0, file physical length, XML physical offset, XML logical length,
    page size 1024.
  * Every 1024-byte physical page holds 1020 logical bytes followed by the CRC-32C (Castagnoli) of those 1020
    bytes, stored big-endian (the byte order libE57Format uses). Offsets in the header and the XML are PHYSICAL
    byte offsets; lengths are LOGICAL (CRC bytes not counted). physical = (logical // 1020) * 1024 + logical % 1020.
  * One binary section (a CompressedVector section) right after the header, at logical offset 48:
      32-byte section header: id 1, 7 reserved zero bytes, section logical length (uint64),
      data physical offset (uint64), index physical offset (uint64, 0 = no index packets).
    then data packets of at most RECORDS_PER_PACKET records each:
      packet type 1, flags 0, packet logical length - 1 (uint16), bytestream count 6 (uint16),
      6 bytestream lengths (uint16), then the 6 bytestreams in prototype order:
      cartesianX, cartesianY, cartesianZ as little-endian IEEE doubles (Float, precision double),
      colorRed, colorGreen, colorBlue bit-packed with 8 bits each (Integer 0..255, so one byte per value),
      then zero padding to a multiple of 4 bytes.
  * The XML section after the binary section, padded with spaces to a multiple of 4 bytes.
  * The last page is filled with zeros, so the file is a whole number of pages.

All integers are little-endian. Coordinates are metres. The XML text, the packet sizes and the bounds formatting
are fixed so the Swift port can reproduce the file exactly; see format_micrometres for the bounds.
"""
import struct
import sys

PAGE = 1024
LOGICAL_PAGE = 1020
HEADER_SIZE = 48
SECTION_HEADER_SIZE = 32
# 18-byte packet header + 2048 * (3 * 8 + 3) = 55314 bytes (+2 padding): under the 64 KiB packet limit, and each
# bytestream (2048 * 8 = 16384 bytes) under the 65535-byte bytestream length limit.
RECORDS_PER_PACKET = 2048
LIBRARY_VERSION = "Scanvas E57 writer 1.0"

# ---------------------------------------------------------------- CRC-32C (Castagnoli, reflected 0x82F63B78)

def _crc_table():
    table = []
    for n in range(256):
        c = n
        for _ in range(8):
            if c & 1:
                c = (c >> 1) ^ 0x82F63B78
            else:
                c >>= 1
        table.append(c)
    return table

CRC_TABLE = _crc_table()


def crc32c(data):
    crc = 0xFFFFFFFF
    t = CRC_TABLE
    for b in data:
        crc = t[(crc ^ b) & 0xFF] ^ (crc >> 8)
    return crc ^ 0xFFFFFFFF


def physical_offset(logical):
    return (logical // LOGICAL_PAGE) * PAGE + logical % LOGICAL_PAGE

# ---------------------------------------------------------------- bounds text


def to_micrometres(v, round_up):
    """Double metres -> integer micrometres, rounded down (minimum) or up (maximum). Non-finite -> 0; clamped to
    +-1e12 m. v * 1e6 is one IEEE double multiplication, so Python and Swift get the same result."""
    if v != v or v in (float("inf"), float("-inf")):
        return 0
    s = v * 1000000.0
    limit = 1.0e18
    if s > limit:
        s = limit
    if s < -limit:
        s = -limit
    i = int(s)  # truncates toward zero, like Int64(_:) in Swift
    if round_up:
        if float(i) < s:
            i += 1
    else:
        if float(i) > s:
            i -= 1
    return i


def format_micrometres(um):
    """Integer micrometres -> decimal metres with exactly 6 decimals, e.g. -1500 -> "-0.001500"."""
    neg = um < 0
    a = -um if neg else um
    whole = a // 1000000
    frac = a % 1000000
    frac_text = str(frac)
    while len(frac_text) < 6:
        frac_text = "0" + frac_text
    text = str(whole) + "." + frac_text
    if neg:
        text = "-" + text
    return text


def cdata(s):
    return "<![CDATA[" + s.replace("]]>", "]]]]><![CDATA[>") + "]]>"

# ---------------------------------------------------------------- XML


def make_xml(file_guid, scan_guid, name, count, section_physical, lo, hi):
    """lo/hi: three doubles each (minimum and maximum of x, y, z), or None when there are no points (bounds 0)."""
    def b(v, up):
        if lo is None:
            return "0.000000"
        return format_micrometres(to_micrometres(v, up))

    x = []
    x.append('<?xml version="1.0" encoding="UTF-8"?>\n')
    x.append('<e57Root type="Structure" xmlns="http://www.astm.org/COMMIT/E57/2010-e57-v1.0">\n')
    x.append('<formatName type="String">' + cdata("ASTM E57 3D Imaging Data File") + '</formatName>\n')
    x.append('<guid type="String">' + cdata(file_guid) + '</guid>\n')
    x.append('<versionMajor type="Integer">1</versionMajor>\n')
    x.append('<versionMinor type="Integer">0</versionMinor>\n')
    x.append('<e57LibraryVersion type="String">' + cdata(LIBRARY_VERSION) + '</e57LibraryVersion>\n')
    x.append('<coordinateMetadata type="String"></coordinateMetadata>\n')
    x.append('<data3D type="Vector" allowHeterogeneousChildren="1">\n')
    x.append('<vectorChild type="Structure">\n')
    x.append('<guid type="String">' + cdata(scan_guid) + '</guid>\n')
    x.append('<name type="String">' + cdata(name) + '</name>\n')
    x.append('<description type="String">' + cdata("Exported by Scanvas. Metres, Z up, floor at 0.") + '</description>\n')
    x.append('<cartesianBounds type="Structure">\n')
    axes = ["x", "y", "z"]
    for k in range(3):
        mn = b(lo[k] if lo else 0.0, False)
        mx = b(hi[k] if hi else 0.0, True)
        x.append('<' + axes[k] + 'Minimum type="Float">' + mn + '</' + axes[k] + 'Minimum>\n')
        x.append('<' + axes[k] + 'Maximum type="Float">' + mx + '</' + axes[k] + 'Maximum>\n')
    x.append('</cartesianBounds>\n')
    x.append('<colorLimits type="Structure">\n')
    for c in ["Red", "Green", "Blue"]:
        x.append('<color' + c + 'Minimum type="Integer">0</color' + c + 'Minimum>\n')
        x.append('<color' + c + 'Maximum type="Integer">255</color' + c + 'Maximum>\n')
    x.append('</colorLimits>\n')
    x.append('<points type="CompressedVector" fileOffset="' + str(section_physical) + '" recordCount="' + str(count) + '">\n')
    x.append('<prototype type="Structure">\n')
    for a in ["X", "Y", "Z"]:
        x.append('<cartesian' + a + ' type="Float" precision="double"/>\n')
    for c in ["Red", "Green", "Blue"]:
        x.append('<color' + c + ' type="Integer" minimum="0" maximum="255"/>\n')
    x.append('</prototype>\n')
    x.append('<codecs type="Vector" allowHeterogeneousChildren="1">\n')
    x.append('</codecs>\n')
    x.append('</points>\n')
    x.append('</vectorChild>\n')
    x.append('</data3D>\n')
    x.append('<images2D type="Vector" allowHeterogeneousChildren="1">\n')
    x.append('</images2D>\n')
    x.append('</e57Root>\n')
    data = "".join(x).encode("utf-8")
    while len(data) % 4 != 0:
        data += b" "
    return data

# ---------------------------------------------------------------- paged writer


class PagedFile:
    """Writes logical bytes; inserts a CRC after every 1020. Page 0 is kept so the header can be patched at the
    end (the file header and the section header both live in page 0)."""

    def __init__(self, f):
        self.f = f
        self.page = bytearray()
        self.logical = 0
        self.page0 = None  # first 1020 logical bytes once page 0 is complete

    def write(self, data):
        i = 0
        n = len(data)
        while i < n:
            room = LOGICAL_PAGE - len(self.page)
            take = min(room, n - i)
            self.page += data[i:i + take]
            i += take
            self.logical += take
            if len(self.page) == LOGICAL_PAGE:
                self._flush()

    def _flush(self):
        if self.page0 is None:
            self.page0 = bytes(self.page)
        self.f.write(bytes(self.page))
        self.f.write(struct.pack(">I", crc32c(self.page)))
        self.page = bytearray()

    def finish(self):
        """Pads the last page with zeros. Returns the physical file length."""
        if len(self.page) > 0:
            self.page += bytes(LOGICAL_PAGE - len(self.page))
            self._flush()
        return self.f.tell()

    def patch_page0(self, offset, data):
        p = bytearray(self.page0)
        p[offset:offset + len(data)] = data
        self.page0 = bytes(p)
        self.f.seek(0)
        self.f.write(self.page0)
        self.f.write(struct.pack(">I", crc32c(self.page0)))


class E57Writer:
    """Streaming writer: append points, then finish(). Coordinates are written as doubles (from the given
    numbers; the app passes float32 values), colours as 0..255."""

    def __init__(self, path, file_guid, scan_guid, name):
        self.f = open(path, "wb")
        self.out = PagedFile(self.f)
        self.file_guid = file_guid
        self.scan_guid = scan_guid
        self.name = name
        self.count = 0
        self.lo = None
        self.hi = None
        self.xs = []
        self.ys = []
        self.zs = []
        self.rs = bytearray()
        self.gs = bytearray()
        self.bs = bytearray()
        # Placeholders: file header and section header, patched in finish().
        self.out.write(bytes(HEADER_SIZE))
        self.out.write(bytes(SECTION_HEADER_SIZE))

    def append(self, x, y, z, r, g, b):
        x = float(x)
        y = float(y)
        z = float(z)
        if self.lo is None:
            self.lo = [x, y, z]
            self.hi = [x, y, z]
        else:
            v = [x, y, z]
            for k in range(3):
                if v[k] < self.lo[k]:
                    self.lo[k] = v[k]
                if v[k] > self.hi[k]:
                    self.hi[k] = v[k]
        self.xs.append(x)
        self.ys.append(y)
        self.zs.append(z)
        self.rs.append(r)
        self.gs.append(g)
        self.bs.append(b)
        self.count += 1
        if len(self.xs) == RECORDS_PER_PACKET:
            self._packet()

    def _packet(self):
        n = len(self.xs)
        if n == 0:
            return
        streams = [
            struct.pack("<%dd" % n, *self.xs),
            struct.pack("<%dd" % n, *self.ys),
            struct.pack("<%dd" % n, *self.zs),
            bytes(self.rs),
            bytes(self.gs),
            bytes(self.bs),
        ]
        length = 6 + 2 * len(streams)
        for s in streams:
            length += len(s)
        padding = (4 - length % 4) % 4
        length += padding
        head = struct.pack("<BBHH", 1, 0, length - 1, len(streams))
        for s in streams:
            head += struct.pack("<H", len(s))
        self.out.write(head)
        for s in streams:
            self.out.write(s)
        self.out.write(bytes(padding))
        self.xs = []
        self.ys = []
        self.zs = []
        self.rs = bytearray()
        self.gs = bytearray()
        self.bs = bytearray()

    def finish(self):
        self._packet()
        section_logical = HEADER_SIZE
        section_length = self.out.logical - section_logical
        xml_logical = self.out.logical
        xml = make_xml(self.file_guid, self.scan_guid, self.name, self.count, physical_offset(section_logical),
                       self.lo, self.hi)
        self.out.write(xml)
        file_length = self.out.finish()
        data_physical = physical_offset(section_logical + SECTION_HEADER_SIZE)
        header = b"ASTM-E57" + struct.pack("<IIQQQQ", 1, 0, file_length, physical_offset(xml_logical), len(xml), PAGE)
        section = struct.pack("<B7xQQQ", 1, section_length, data_physical, 0)
        self.out.patch_page0(0, header + section)
        self.f.close()

# ---------------------------------------------------------------- test clouds (shared with Tests/E57/main.swift)

FILE_GUID = "{6A3B1F2E-0C4D-4E5F-8A9B-1C2D3E4F5A6B}"
SCAN_GUID = "{0F1E2D3C-4B5A-4968-8776-A5B4C3D2E1F0}"


class Rng:
    """xorshift64*: the same integer sequence in Python and Swift."""

    def __init__(self, seed):
        self.s = seed & 0xFFFFFFFFFFFFFFFF

    def next(self):
        s = self.s
        s ^= s >> 12
        s ^= (s << 25) & 0xFFFFFFFFFFFFFFFF
        s ^= s >> 27
        self.s = s
        return (s * 0x2545F4914F6CDD1D) & 0xFFFFFFFFFFFFFFFF


def test_cases():
    """(name, count, seed, shift, scene name). Coordinate = k * 2**shift with k a signed 24-bit integer, so every
    value is exact in float32 and double in both languages."""
    return [
        ("empty", 0, 1, -10, "Empty"),
        ("one", 1, 2, -10, "One point"),
        ("thousand", 1000, 3, -10, "Scan"),
        ("large", 1000, 4, 0, "Big ]]> name, éè المسح"),
        ("hundredk", 100000, 5, -12, "Scan"),
        ("million", 1000000, 6, -10, "Scan"),
    ]


def test_points(count, seed, shift):
    rng = Rng(seed)
    scale = 2.0 ** shift
    for _ in range(count):
        v = []
        for _k in range(3):
            k = (rng.next() >> 40) & 0xFFFFFF  # 24 bits
            v.append(float(k - 0x800000) * scale)
        c = rng.next()
        yield v[0], v[1], v[2], (c >> 8) & 0xFF, (c >> 16) & 0xFF, (c >> 24) & 0xFF


def write_case(path, case):
    name, count, seed, shift, scene = case
    w = E57Writer(path, FILE_GUID, SCAN_GUID, scene)
    for p in test_points(count, seed, shift):
        w.append(*p)
    w.finish()


def fnv1a64(path):
    h = 0xCBF29CE484222325
    with open(path, "rb") as f:
        data = f.read()
    for b in data:
        h ^= b
        h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h, len(data)


if __name__ == "__main__":
    import os
    out = sys.argv[2] if len(sys.argv) > 2 else "."
    os.makedirs(out, exist_ok=True)
    assert crc32c(b"123456789") == 0xE3069283
    for case in test_cases():
        path = os.path.join(out, case[0] + ".e57")
        write_case(path, case)
        h, n = fnv1a64(path)
        print('("%s", 0x%016X, %d),' % (case[0], h, n))
