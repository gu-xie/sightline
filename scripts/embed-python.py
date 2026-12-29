"""Bundle the current uv-managed, relocatable CPython and locked RTC libraries."""

import shutil
import sys
from pathlib import Path

target = Path(sys.argv[1])
if sys.version_info[:2] != (3, 12) or sys.prefix == sys.base_prefix:
    raise RuntimeError("Use the project's uv-managed Python 3.12 environment.")
base = Path(sys.base_prefix)
(target / "bin").mkdir(parents=True)
shutil.copy2(base / "bin/python3.12", target / "bin/python3.12")
# Keep Python's license and installed dependency licenses. Never copy user site
# packages, caches, editable project files, tool executables or virtualenv paths.
lib = Path("lib/python3.12")
shutil.copytree(
    base / lib,
    target / lib,
    ignore=shutil.ignore_patterns(
        "site-packages",
        "__pycache__",
        "*.pyc",
        "ensurepip",
        "idlelib",
        "tkinter",
        "_tkinter.*",
    ),
)
shutil.copytree(
    Path(sys.prefix) / lib / "site-packages",
    target / lib / "site-packages",
    ignore=shutil.ignore_patterns(
        "__pycache__", "*.pyc", "_virtualenv.*", "direct_url.json"
    ),
)
for library in (base / "lib").glob("libpython*.dylib"):
    shutil.copy2(library, target / "lib" / library.name)
