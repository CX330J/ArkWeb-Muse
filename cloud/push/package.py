import argparse
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from io import BytesIO
from urllib.request import urlopen
from zipfile import ZIP_DEFLATED, ZipFile

SOURCE = Path(__file__).resolve().parent
FILES = ("index.py", "huawei.py", "storage.py", "schema.sql", "notify_schema.sql", "notify_store.py",
         "sdk_api.py", "sdk_store.py", "sdk_schema.sql", "sdk_receiver.py")
SDK_COMMIT = "9375b45988fd8ddf3cf4eaae10ed5a9f402599a8"
SDK_ARCHIVE = "https://codeload.github.com/facebookincubator/muse-gadget-sdk/zip/" + SDK_COMMIT


def add_sdk(stage, source=None):
    """Bundle the audited official SDK; no pairing state or installer is copied."""
    if source is not None:
        revision = subprocess.run(["git", "-C", str(source), "rev-parse", "HEAD"], check=True,
                                  capture_output=True, text=True).stdout.strip()
        if revision != SDK_COMMIT:
            raise ValueError("SDK checkout must match " + SDK_COMMIT)
        subprocess.run(["git", "-C", str(source), "diff", "--exit-code", "HEAD", "--", "linux/src/musegadget"],
                       check=True, capture_output=True)
        shutil.copytree(source / "linux/src/musegadget", stage / "musegadget",
                        ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
        shutil.copyfile(source / "LICENSE", stage / "MUSE_SDK_LICENSE")
    else:
        with urlopen(SDK_ARCHIVE, timeout=45) as reply:
            archive_bytes = reply.read(32 * 1024 * 1024 + 1)
        if len(archive_bytes) > 32 * 1024 * 1024:
            raise ValueError("SDK archive size exceeded")
        with ZipFile(BytesIO(archive_bytes)) as archive:
            prefix = "muse-gadget-sdk-" + SDK_COMMIT + "/"
            for item in archive.infolist():
                if item.filename == prefix + "LICENSE":
                    (stage / "MUSE_SDK_LICENSE").write_bytes(archive.read(item))
                package_prefix = prefix + "linux/src/musegadget/"
                if not item.is_dir() and item.filename.startswith(package_prefix):
                    relative = Path(item.filename[len(package_prefix):])
                    if ".." in relative.parts or relative.is_absolute():
                        raise ValueError("invalid SDK archive path")
                    destination = stage / "musegadget" / relative
                    destination.parent.mkdir(parents=True, exist_ok=True)
                    destination.write_bytes(archive.read(item))
    (stage / "MUSE_SDK_VERSION").write_text(SDK_COMMIT + "\n", encoding="utf-8")


def build(output, sdk_source=None):
    output.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory() as directory:
        stage = Path(directory)
        subprocess.run([
            sys.executable, "-m", "pip", "install", "--isolated", "--disable-pip-version-check",
            "--ignore-installed", "--target", str(stage), "--requirement", str(SOURCE / "requirements.txt"),
            "--implementation", "cp", "--python-version", "3.10", "--abi", "cp310",
            "--platform", "manylinux_2_28_x86_64", "--platform", "manylinux2014_x86_64",
            "--only-binary=:all:", "--no-compile",
        ], check=True)
        for name in FILES:
            shutil.copyfile(SOURCE / name, stage / name)
        add_sdk(stage, sdk_source)
        with ZipFile(output, "w", compression=ZIP_DEFLATED, compresslevel=7) as archive:
            for item in sorted(stage.rglob("*")):
                if item.is_file() and item.suffix != ".pyc":
                    archive.write(item, item.relative_to(stage).as_posix())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Build one Linux x86_64 FunctionGraph Python 3.10 ZIP.")
    parser.add_argument("output", type=Path)
    parser.add_argument("--sdk-source", type=Path, help="Optional official SDK Git checkout at the pinned commit")
    args = parser.parse_args()
    build(args.output.resolve(), args.sdk_source.resolve() if args.sdk_source else None)
