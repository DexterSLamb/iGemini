"""Check this project's single-volume Inno 6.7 LZMA2 payload without installing it."""
import hashlib
import json
import lzma
import mmap
import re
import struct
import sys
import zlib
from pathlib import Path


LOCATION = struct.Struct("<IIQQQQ32sQIIB")
SIGNATURE = b"Inno Setup Setup Data (6.7.0)"
APP_PREFIX = "{app}\\".encode("utf-16le")
CONTROLS = ("python-manifest.py", "preinstall-stop.ps1")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest(file):
    with file.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").digest()


def block(data, offset):
    checksum, length, method = struct.unpack_from("<IQB", data, offset)
    require(zlib.crc32(data[offset+4:offset+13]) == checksum, "Inno header CRC")
    start = offset + 13
    end = start + length
    require(method == 1 and end <= len(data), "Unexpected Inno metadata format")
    compressed = bytearray()
    for pos in range(start, end, 4100):
        part = data[pos+4:min(pos+4100, end)]
        require(zlib.crc32(part) == struct.unpack_from("<I", data, pos)[0], "Inno block CRC")
        compressed.extend(part)
    require(compressed[0] == 93, "Unexpected Inno LZMA parameters")
    filters = [{"id": lzma.FILTER_LZMA1, "dict_size": int.from_bytes(compressed[1:5], "little")}]
    return end, lzma.decompress(compressed[5:], format=lzma.FORMAT_RAW, filters=filters)


def destinations(meta, count):
    names = {}
    for match in re.finditer(re.escape(APP_PREFIX), meta):
        start = match.start()
        length = struct.unpack_from("<I", meta, start - 4)[0]
        end = start + length
        if length % 2 or not 14 <= length <= 2048 or end + 113 > len(meta):
            continue
        name = meta[start+len(APP_PREFIX):end].decode("utf-16le").replace("\\", "/")
        if not name or "\0" in name or name.endswith("/") or meta[end:end+24] != bytes(24):
            continue
        callback_length = struct.unpack_from("<I", meta, end + 24)[0]
        if callback_length not in (0, len("VerifyPythonRuntime") * 2):
            continue
        location = struct.unpack_from("<I", meta, end + 109 + callback_length)[0]
        if location < count:
            callback = meta[end+28:end+28+callback_length]
            expected = "VerifyPythonRuntime".encode("utf-16le") if name == "run-server.ps1" else b""
            require(callback == expected, f"Incorrect installer callback: {name}")
            require(name not in names, f"Duplicate destination: {name}")
            names[name] = location
    return names


def restore_calls(payload):
    restored = bytearray(payload)
    jump = re.compile(br"[\xe8\xe9]")
    for start in range(0, len(restored), 65536):
        cursor = start
        limit = min(len(restored), start + 65536) - 4
        while match := jump.search(restored, cursor, limit):
            cursor = match.end()
            if restored[cursor + 3] in (0, 255):
                relative = int.from_bytes(restored[cursor:cursor+3], "little") - cursor - 4
                restored[cursor:cursor+3] = (relative & 0xffffff).to_bytes(3, "little")
                if relative & 0x800000:
                    restored[cursor + 3] ^= 255
            cursor += 4
    return restored


def unpack(data):
    header = data.rfind(b"Inno Setup Setup Data")
    require(header > 0 and data[header:header+len(SIGNATURE)] == SIGNATURE, "Unexpected Inno data version")
    offset, meta = block(data, header + 117)
    _, locations = block(data, offset)
    records = list(LOCATION.iter_unpack(locations))
    names = destinations(meta, len(records))
    packed = records[0][5]
    start = header - packed
    require(data[start-4:start+1] == b"zlb\x1a\x1c", "Expected a single 64 MiB LZMA2 stream")
    filters = [{"id": lzma.FILTER_LZMA2, "dict_size": 1 << 26}]
    data.seek(start + 1)
    position = 0
    with lzma.LZMAFile(data, format=lzma.FORMAT_RAW, filters=filters) as stream:
        for index, record in enumerate(records):
            first, last, segment, offset, size, compressed, checksum, *_, flags = record
            require(first == last == segment == 0 and offset == position and compressed == packed
                    and flags in (16, 20) and size < 512 << 20, f"Unsupported Inno record {index}")
            payload = stream.read(size)
            if flags == 20:
                payload = restore_calls(payload)
            require(len(payload) == size and hashlib.sha256(payload).digest() == checksum,
                    f"Inno payload mismatch at record {index}")
            position += size
        require(not stream.read(1), "Trailing payload")
    require(set(range(len(records))) - set(names.values()) == {0, len(records) - 1},
            "Unexpected installation entries")
    names[CONTROLS[0]] = 0
    names[CONTROLS[1]] = len(records) - 1
    return {name: records[index][6] for name, index in names.items()}


def compare(expected, actual):
    different = sorted(name for name in expected.keys() | actual.keys()
                       if expected.get(name) != actual.get(name))
    require(not different, f"{len(different)} payload differences: {different[:8]}")


def verify(source):
    installer = source / "scripts/windows/installer"
    version = (installer / "VERSION").read_text().strip()
    package = installer / "Output" / f"iGemini-Setup-x64-v{version}.exe"
    stage = installer / "staging"
    with package.open("rb") as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as data:
        actual = unpack(data)
    expected = {path.relative_to(stage).as_posix(): digest(path) for path in stage.rglob("*")
                if path.is_file() and path.relative_to(stage).parts[0] != "branding"}
    expected.update({name: digest(installer / name) for name in CONTROLS})
    compare(expected, actual)
    release = json.loads((source / "scripts/common/claude-code-release.json").read_bytes())
    require(actual["claude/bin/claude.exe"].hex() == release["platforms"]["win32-x64"]["binarySha256"],
            "Incorrect Claude executable")
    for item in ("runtime/node/node.exe", "runtime/python/python.exe", "runtime/pandoc/pandoc.exe",
                 "claude/bin/claude.exe", "shell/WebView2Loader.dll"):
        with (stage / item).open("rb") as binary:
            binary.seek(60)
            binary.seek(int.from_bytes(binary.read(4), "little"))
            require(binary.read(6) == b"PE\0\0\x64\x86", f"Not x64: {item}")
    for item in ("shell/iGemini.exe", "runtime/python.sha256", "legal/SOURCE.txt",
                 "legal/LICENSE-AGPL-3.0.txt", "legal/igemini-claudecodeui.patch",
                 "claudecodeui/dist/index.html", "claudecodeui/dist-server/server/index.js"):
        require(item in actual, f"Missing {item}")
    require(actual["legal/igemini-claudecodeui.patch"] == digest(source / "vendor/igemini-claudecodeui.patch"),
            "Incorrect branding patch")
    services = stage / "claudecodeui/dist-server/server/modules/websocket/services"
    for module in ("round-terminal-replay.js", "terminal-checkpoint.js"):
        require("terminal-pages.js" in (services / module).read_text(encoding="utf-8"), module)
    require((services / "terminal-pages.js").is_file(), "Missing terminal paging support")
    patches = source / "scripts/non-docker/session-patches"
    for patch in patches.glob("*.patch"):
        require(actual["legal/session-patches/" + patch.name] == digest(patch), patch.name)
    print(f"Verified {len(actual)} files: {package.name} SHA-256 {digest(package).hex()}")
    return actual


if __name__ == "__main__":
    cold, offline = map(Path, sys.argv[1:])
    compare(verify(cold), verify(offline))
    print("Cold and offline installer payloads match")
