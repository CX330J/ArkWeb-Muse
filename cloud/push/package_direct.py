"""Bundle the explicit cloud task sender, with no credentials or services."""
import argparse
import hashlib
import json
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo


SOURCE = Path(__file__).resolve().parent
FILES = ("send_direct.py", "huawei.py", "requirements-direct.txt",
         "DIRECT-PUSH.md", "package_direct.py")


def build(output):
    contents = [(name, (SOURCE / name).read_bytes()) for name in FILES]
    output.parent.mkdir(parents=True, exist_ok=True)
    # Exclusive creation preserves any previously delivered archive.
    with ZipFile(output, "x", compression=ZIP_DEFLATED, compresslevel=7) as archive:
        for name, content in contents:
            item = ZipInfo("cloud/push/" + name, date_time=(2026, 12, 21, 0, 0, 0))
            item.compress_type = ZIP_DEFLATED
            item.external_attr = 0o644 << 16
            archive.writestr(item, content)
    return hashlib.sha256(output.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description="Bundle the direct Huawei sender source only.")
    parser.add_argument("output", type=Path, help="new ZIP path; an existing file is never replaced")
    options = parser.parse_args()
    checksum = build(options.output.resolve())
    print(json.dumps({"files": len(FILES), "sha256": checksum}))


if __name__ == "__main__":
    main()
