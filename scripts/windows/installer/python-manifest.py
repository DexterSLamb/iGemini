import argparse
import hashlib
import json
import os
from pathlib import Path


def inventory(root: Path) -> dict[str, str]:
    result = {}
    if not root.is_dir() or root.is_symlink() or root.is_junction():
        raise ValueError("Invalid embedded Python directory")
    for directory, subdirs, files in os.walk(root, onerror=raise_error):
        for name in subdirs + files:
            path = Path(directory, name)
            if path.is_symlink() or path.is_junction():
                raise ValueError(f"Unexpected link: {path}")
        for name in files:
            path = Path(directory, name)
            with path.open("rb") as stream:
                result[path.relative_to(root).as_posix()] = hashlib.file_digest(stream, "sha256").hexdigest()
    for required in ("python.exe", "python3.dll", "Lib/site-packages/pymupdf/__init__.py"):
        if required not in result:
            raise ValueError(f"Missing embedded Python file: {required}")
    return result


def raise_error(error: OSError) -> None:
    raise error


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("operation", choices=("write", "verify"))
    parser.add_argument("root", type=Path)
    parser.add_argument("manifest", type=Path)
    args = parser.parse_args()
    actual = inventory(args.root)
    if args.operation == "write":
        args.manifest.write_text(json.dumps(actual, sort_keys=True), encoding="utf-8")
    elif actual != json.loads(args.manifest.read_text(encoding="utf-8")):
        raise SystemExit("Embedded Python does not match the build manifest")
    print(f"{args.operation}: {len(actual)} embedded Python files")


if __name__ == "__main__":
    main()
