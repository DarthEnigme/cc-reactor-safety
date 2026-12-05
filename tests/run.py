"""Runs startup.lua's scenarios outside Minecraft, or renders its screen.

    python tests/run.py              run tests/tests.lua against startup.lua
    python tests/run.py --preview    print the screen at a few sizes (tests/preview.lua)

Needs Lua through lupa:  pip install -r tests/requirements.txt
"""
import subprocess
import sys
from pathlib import Path

from lupa import lua54

HERE = Path(__file__).parent


def read(path):
    return path.read_text(encoding="utf-8")


def main():
    # startup.lua is built from src/: test what the computer will actually download.
    build = HERE.parent / "tools" / "build.py"
    if subprocess.run([sys.executable, str(build), "--check"]).returncode != 0:
        return 1
    script = "preview.lua" if "--preview" in sys.argv[1:] else "tests.lua"
    lua = lua54.LuaRuntime()
    lua.execute(read(HERE / "harness.lua"))
    run = lua.eval("function(source, code, name) return load(code, '=' .. name)(source) end")
    failed = run(read(HERE.parent / "startup.lua"), read(HERE / script), script)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
