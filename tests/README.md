# Tests

These run `startup.lua` outside Minecraft, in plain Lua 5.4, against fake CC: Tweaked peripherals. They check the program's logic but do not replace testing in-game.

```
pip install -r tests/requirements.txt
python tests/run.py              # run every scenario
python tests/run.py --preview    # print the screen at 51x19, 57x24 and 79x38
```

| File | What it holds |
|---|---|
| `harness.lua` | The fake world: Block Reader, Rod Inputs, chests, tanks, Energy Cubes, redstone, settings, files, screens |
| `tests.lua` | The scenarios: coolant tank, energy cube, screen, and existing safety behaviour |
| `preview.lua` | A running reactor drawn as text |
| `run.py` | Loads the harness and runs one of the two scripts |

`run.py` first checks that `startup.lua` matches `src/` (`python tools/build.py --check`), so the tests run against the file the computer downloads.

## How it works

`loadProgram` takes `startup.lua` up to its `---- Start` section and returns its local functions instead of starting the loops. A test then calls `P.tick(seconds)`, which:
1. advances the clock;
2. runs one pass of the telemetry loop;
3. runs one safety check.

A test changes the world between ticks. For example, it can set `W.heat` or empty a tank.

`P.screen(w, h)` draws the screen and returns it as text. Coloured blank cells are shown as symbols:

| Symbol | Colour |
|---|---|
| `#` | cyan |
| `+` | lime |
| `-` | red |
| `o` | orange |
| `=` | yellow |

## Differences from the game

- CC's Lua rounds floats given to `%d` down. Lua 5.4 raises an error instead, so the harness changes `string.format` to round them down too.
- Reading an unknown global is an error. A function that uses something defined further down in `src/` would get `nil` in the game, so the harness fails it here instead. `mekanismEnergyHelper` is the one optional global.
- Peripheral method names and return values match what the program uses, not every detail of the mods. For example, an empty Create tank returns no tanks.
