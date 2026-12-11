"""Research-only GGUF v3 comparison; no inference or admission authorization.

Verify each whole-file SHA/size, then compare tensor layout and the entire
aligned data section (including padding). Equal data/layout is narrower than
functional equivalence or proof of training lineage. No dependency on Ollama,
llama.cpp, NumPy or a remote model executable.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import struct
import tempfile

HEADER_LIMIT = 64 * 1024 * 1024
WIDTH = {0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1,
         10: 8, 11: 8, 12: 8}
CHUNK = 1024 * 1024


def digest_span(fp, start, size):
    if start < 0 or size < 0:
        raise ValueError("negative span")
    fp.seek(start)
    h = hashlib.sha256()
    while size:
        data = fp.read(min(CHUNK, size))
        if not data:
            raise ValueError("truncated span")
        h.update(data)
        size -= len(data)
    return h.hexdigest()


class Header:
    def __init__(self, fp, size):
        self.fp, self.size = fp, min(size, HEADER_LIMIT)

    def read(self, n):
        if n < 0 or n > self.size - self.fp.tell():
            raise ValueError("header exceeds bound")
        b = self.fp.read(n)
        if len(b) != n:
            raise ValueError("truncated header")
        return b

    def num(self, fmt):
        return struct.unpack("<" + fmt, self.read(struct.calcsize("<" + fmt)))[0]

    def string(self):
        n = self.num("Q")
        if n > 16 * 1024 * 1024:
            raise ValueError("oversize string")
        return self.read(n)

    def value(self, kind):
        if kind in WIDTH:
            return self.read(WIDTH[kind])
        if kind == 8:
            return self.string()
        if kind == 9:
            element, count = self.num("I"), self.num("Q")
            if count > 2_000_000:
                raise ValueError("oversize array")
            if element in WIDTH:
                self.read(count * WIDTH[element])
            elif element == 8:
                for _ in range(count):
                    self.string()
            else:
                raise ValueError("unsupported array type")
            return None
        raise ValueError("unsupported metadata type")


def inspect(path, expected_sha, expected_size):
    if not re.fullmatch(r"[a-f0-9]{64}", expected_sha) or expected_size <= 0:
        raise ValueError("invalid expected identity")
    with Path(path).open("rb") as fp:
        size = os.fstat(fp.fileno()).st_size
        if size != expected_size or digest_span(fp, 0, size) != expected_sha:
            raise ValueError("whole-file identity mismatch")
        fp.seek(0)
        h = Header(fp, size)
        if h.read(4) != b"GGUF" or h.num("I") != 3:
            raise ValueError("only little-endian GGUF v3 supported")
        tensors, fields = h.num("Q"), h.num("Q")
        if not 0 < tensors <= 100_000 or fields > 100_000:
            raise ValueError("invalid counts")
        metadata, table = {}, {}
        alignment = 32
        for _ in range(fields):
            key = h.string().decode("utf-8", "strict")
            if not key or key in metadata:
                raise ValueError("invalid metadata key")
            start = fp.tell()
            kind = h.num("I")
            value = h.value(kind)
            end = fp.tell()
            metadata[key] = digest_span(fp, start, end - start)
            fp.seek(end)
            if key == "general.alignment":
                if kind != 4:
                    raise ValueError("invalid alignment type")
                alignment = struct.unpack("<I", value)[0]
        if not 1 <= alignment <= 4096 or alignment & (alignment - 1):
            raise ValueError("invalid alignment")
        for _ in range(tensors):
            name = h.string().decode("utf-8", "strict")
            rank = h.num("I")
            if not name or name in table or not 1 <= rank <= 4:
                raise ValueError("invalid tensor descriptor")
            dims = tuple(h.num("Q") for _ in range(rank))
            kind, offset = h.num("I"), h.num("Q")
            if not all(dims) or offset % alignment:
                raise ValueError("invalid tensor shape or offset")
            table[name] = (dims, kind, offset)
        start = (fp.tell() + alignment - 1) // alignment * alignment
        length = size - start
        offsets = [v[2] for v in table.values()]
        if length <= 0 or len(set(offsets)) != len(offsets) or min(offsets) != 0 or max(offsets) >= length:
            raise ValueError("invalid tensor data section")
        payload = digest_span(fp, start, length)
        # Check identity again to detect changes during inspection.
        if os.fstat(fp.fileno()).st_size != size or digest_span(fp, 0, size) != expected_sha:
            raise ValueError("file changed during inspection")
        return {"sha256": expected_sha, "size": size, "alignment": alignment,
                "data_start": start, "data_bytes": length, "data_sha256": payload,
                "metadata": metadata, "table": table}


def compare(left, right):
    table_equal = left["table"] == right["table"]
    data_equal = (left["data_bytes"], left["data_sha256"]) == (right["data_bytes"], right["data_sha256"])
    keys = sorted(set(left["metadata"]) | set(right["metadata"]))
    changes = [key for key in keys if left["metadata"].get(key) != right["metadata"].get(key)]
    return {"scope": "RESEARCH_ONLY_NO_ADMISSION",
            "status": "IDENTICAL_LAYOUT_AND_PAYLOAD" if table_equal and data_equal else "LAYOUT_OR_PAYLOAD_DIFFERS",
            "layout_equal": table_equal, "data_equal": data_equal,
            "changed_metadata_keys": changes,
            "left": {k: v for k, v in left.items() if k not in ("metadata", "table")},
            "right": {k: v for k, v in right.items() if k not in ("metadata", "table")},
            "left_tensors": len(left["table"]), "right_tensors": len(right["table"])}


def self_test():
    def s(x):
        return struct.pack("<Q", len(x)) + x

    def fixture(name, payload):
        b = b"GGUF" + struct.pack("<IQQ", 3, 1, 1)
        b += s(b"general.name") + struct.pack("<I", 8) + s(name)
        b += s(b"weight") + struct.pack("<IQIQ", 1, 8, 0, 0)
        b += b"\0" * (-len(b) % 32)
        return b + payload

    with tempfile.TemporaryDirectory() as temp:
        def run(label, blob):
            p = Path(temp) / label
            p.write_bytes(blob)
            return inspect(p, hashlib.sha256(blob).hexdigest(), len(blob))
        left = run("left", fixture(b"short", b"A" * 32))
        right = run("right", fixture(b"longer-name" * 10, b"A" * 32))
        good = compare(left, right)
        assert good["status"] == "IDENTICAL_LAYOUT_AND_PAYLOAD"
        assert good["changed_metadata_keys"] == ["general.name"]
        assert compare(left, run("changed", fixture(b"short", b"B" * 32)))["status"] == "LAYOUT_OR_PAYLOAD_DIFFERS"
        try:
            inspect(Path(temp) / "left", "0" * 64, left["size"])
        except ValueError:
            pass
        else:
            raise AssertionError("wrong hash accepted")
        try:
            run("malformed", b"GGUF" + struct.pack("<IQQ", 3, 1, 1))
        except ValueError:
            pass
        else:
            raise AssertionError("truncated header accepted")
    print("GGUF research comparison controls passed.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("left", nargs="?")
    parser.add_argument("right", nargs="?")
    parser.add_argument("--left-sha")
    parser.add_argument("--right-sha")
    parser.add_argument("--left-size", type=int)
    parser.add_argument("--right-size", type=int)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        self_test()
    else:
        if not all((args.left, args.right, args.left_sha, args.right_sha, args.left_size, args.right_size)):
            parser.error("two files and both exact identities are required")
        print(json.dumps(compare(inspect(args.left, args.left_sha, args.left_size),
                                 inspect(args.right, args.right_sha, args.right_size)), indent=2))
