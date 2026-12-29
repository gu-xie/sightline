"""Bundle the current uv-managed, relocatable CPython and locked RTC libraries."""

import shutil
import subprocess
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
# The uv installation rewrites build-time paths to the local user's home.
# Resolve them against the installed bundle instead, even after it moves.
for config in (target / lib).glob("_sysconfigdata*.py"):
    source = config.read_text()
    if str(base) in source:
        config.write_text(
            source.replace(str(base), "@SIGHTLINE_PYTHON@")
            + """
import sys
build_time_vars = {
    k: v.replace('@SIGHTLINE_PYTHON@', sys.base_prefix) if isinstance(v, str) else v
    for k, v in build_time_vars.items()
}
"""
        )

# The managed macOS interpreter is statically linked. Do not ship an unused
# development dylib whose install name points back into the build machine.
python = target / "bin/python3.12"
if "libpython" in subprocess.check_output(["otool", "-L", str(python)], text=True):
    raise RuntimeError("Expected the standalone uv-managed Python 3.12 runtime.")
