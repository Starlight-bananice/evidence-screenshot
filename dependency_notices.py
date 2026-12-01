"""Collect license notices for the workbook/document helper bundled with the app."""
import importlib.metadata as metadata
import shutil
import sys
from pathlib import Path

destination = Path(sys.argv[1])
destination.mkdir(parents=True, exist_ok=True)
for name in ("pyinstaller", "openpyxl", "et-xmlfile", "lxml", "Pillow", "tzdata"):
    package = metadata.distribution(name)
    folder = destination / name
    folder.mkdir(exist_ok=True)
    for entry in package.files or ():
        if "licenses" in entry.parts or entry.name.lower().startswith(("license", "copying", "notice")):
            source = package.locate_file(entry)
            if source.is_file():
                shutil.copyfile(source, folder / entry.name)

stdlib = Path(sys.base_prefix) / "lib" / f"python{sys.version_info.major}.{sys.version_info.minor}"
python_notice = stdlib / "LICENSE.txt"
if python_notice.is_file():
    shutil.copyfile(python_notice, destination / "Python-LICENSE.txt")
