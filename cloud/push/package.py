"""Build the minimal ArkWeb-Muse FunctionGraph runtime ZIP."""
import argparse
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, ZipFile

SOURCE = Path(__file__).resolve().parent
FILES = (
    "index.py",
    "huawei.py",
    "storage.py",
    "schema.sql",
    "notify_schema.sql",
    "notify_store.py",
)


def build(output):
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
        with ZipFile(output, "w", compression=ZIP_DEFLATED, compresslevel=7) as archive:
            for item in sorted(stage.rglob("*")):
                if item.is_file() and item.suffix != ".pyc":
                    archive.write(item, item.relative_to(stage).as_posix())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Build the ArkWeb-Muse FunctionGraph Python 3.10 ZIP.")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    build(args.output.resolve())
