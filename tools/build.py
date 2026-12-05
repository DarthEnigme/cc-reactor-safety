"""Builds startup.lua from the files in src/.

    python tools/build.py           write startup.lua
    python tools/build.py --check   exit 1 if startup.lua is not up to date

The computer runs one file, which the UPDATE button downloads, so src/ is joined
rather than loaded with require. The files share one scope, in this order: a file
can only use what an earlier file (or an earlier line) defines.
"""
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ORDER = [
    "config.lua",     # header, settings, CONFIG
    "state.lua",      # shared state: mode, latch, shutdown kinds, histories, try, now
    "log.lua",        # event log and alert queue
    "latch.lua",      # modes, trip, the saved shutdown
    "sensors.lua",    # reactor, Rod Inputs, coolant, dump chest, shutdown path
    "shutdown.lua",   # moving fuel to the dump chest
    "energy.lua",     # Energy Cubes and Induction Matrix ports
    "demand.lua",     # when to idle and wake: SU or energy storage
    "restart.lua",    # refuelling and restart rules
    "safety.lua",     # buttons queue, the safety check and its loop
    "telemetry.lua",  # supply, Stressometer and energy readings, low-supply shutdown
    "refill.lua",     # topping up Rod Inputs from the supply chest
    "alerts.lua",     # Chat Box and webhook
    "update.lua",     # download from GitHub
    "display.lua",    # what the screen shows: numbers, colours, rows
    "screen.lua",     # drawing, buttons, touch and keys
    "main.lua",       # start-up
]


def build():
    return "".join((ROOT / "src" / name).read_text(encoding="utf-8") for name in ORDER)


def main():
    target = ROOT / "startup.lua"
    text = build()
    if "--check" in sys.argv[1:]:
        if target.read_text(encoding="utf-8") != text:
            print("startup.lua is out of date: run python tools/build.py")
            return 1
        return 0
    target.write_text(text, encoding="utf-8", newline="\n")
    print(f"startup.lua: {len(text.splitlines())} lines from {len(ORDER)} files")
    return 0


if __name__ == "__main__":
    sys.exit(main())
