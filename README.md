# cc-reactor-safety

> **This project has moved to [earlgrey-cc](https://github.com/DarthEnigme/earlgrey-cc/tree/main/reactor-safety).** This repo is no longer updated. A computer already running the script switches to the new location the next time you update it from the in-game screen.

This is a safety controller for a **Create: Nuclear** reactor. It runs on a **CC: Tweaked** computer.

The computer reads the reactor's heat. If the heat reaches 90% of the meltdown limit, it shuts the reactor down by moving every fuel rod into a dump chest. Graphite rods stay in place. When it is safe again, it puts the same rods back.

It can also:
- shut down on low coolant or low graphite;
- refill the Rod Inputs from a chest;
- idle the reactor when its power isn't needed;
- send alerts to Minecraft chat or Discord.

> **Disclaimer:** this has been checked with the tests in `tests/` and used in one world. Make sure it works in yours before relying on it.

## What you need

| Mod | Needed for |
|---|---|
| CC: Tweaked | the computer, modems, monitors, speaker |
| Advanced Peripherals | **Block Reader** (required); Chat Box for alerts (optional) |
| Create: Nuclear | the reactor |
| Create | Stressometer, to measure SU (optional) |
| Mekanism | Energy Cubes or an Induction Matrix, for idling based on stored energy (optional) |

## Install

Run these on the computer. The program must be called `startup.lua` so that it starts by itself and can update itself.

```
wget https://raw.githubusercontent.com/DarthEnigme/earlgrey-cc/main/reactor-safety/startup.lua startup.lua
set reactor.dumpChest minecraft:chest_0
reboot
```

When everything it needs is connected, the screen shows **ARMED**. Until then, it shows **NOT PROTECTED**, and the second line says what's missing.

## Wiring

Everything except redstone connects through **one network** of wired modems and networking cable. Right-click a modem to connect it: it turns red and the chat shows the peripheral's name, which the `set` commands need.

```
                    [Reactor Controller]
                           ▲ faces it
                     [Block Reader]──┐
                                     │
 [Rod Input]─modem┐                  │
 [Rod Input]─modem┤                  │
 [Dump chest]─modem┤                 │
 [Supply chest]─modem┤ (optional)    │
 [Fluid Input]─modem┤ or [Coolant tank]─modem
 [Energy Cube / Induction Port]─modem┤ (optional)
 [Stressometer]─modem┘ (optional)    │
          └──────── cable ────────[modem]─[COMPUTER]
                                         top:  alarm
                                         back: permit
                                         left: demand input
```

**Required:**
- **Block Reader.** It must face the Reactor Controller. It can sit next to the computer or be on the network.
- **A modem on every Rod Input.** If one is missing, the reactor is never armed.
- **Dump chest.** It must be on the network, not placed against a side of the computer, because items only move between peripherals on the cable. It needs one free slot per Rod Input.

**Redstone on the computer:**

| Side | Direction | Meaning |
|---|---|---|
| back | output | On only while ARMED. Wire it to anything that should only run while the reactor is protected. |
| top | output | Alarm. On during a shutdown, but not while idling. |
| left | input | A signal here means power is wanted. It stops the reactor from idling and restarts it if it is idle. |

**Optional extras:** these work next to the computer or on the network.
- monitors: they show the same screen and their buttons work;
- a speaker;
- a Chat Box;
- a Stressometer.

## Coolant

Coolant checks enable two things: a shutdown on low coolant, and automatic restarts after a fault. Set up **one** of these:

1. **A modem on every Fluid Input** (best). This reads the coolant inside the reactor. It is only used if *every* Fluid Input has one.
2. **The supply tank.** Use this when a pipe uses the Fluid Input's only face. Put a modem on the tank that feeds the pipe, then run:
   ```
   set reactor.coolantTank create:fluid_tank_0
   ```
   The screen labels this level **Tank**. It measures the tank, not the reactor, so a stopped pump or a broken pipe is **not** detected. The overheat shutdown still catches that case. Power the pump separately from the computer.

| Coolant | Shuts down below | Restarts from |
|---|---|---|
| Water | 2,000 mB | 4,000 mB |
| Nitrogen | 200 mB | 400 mB |

The low level has to be read 3 times in a row before the reactor shuts down. A tank holding any other fluid counts as empty.

If neither option is set up, the screen shows *not monitored*. Overheat protection still works, but after a fault someone has to check the coolant and press START.

## Shutdowns and restarts

| Cause | Kind | What happens next |
|---|---|---|
| Heat at 90% of the limit | fault | Restarts by itself, if allowed (see below) |
| Low graphite or coolant, read 3 times in a row | fault | Restarts by itself, if allowed |
| Block Reader lost, 3 failed reads in a row | fault | Restarts by itself, if allowed |
| STOP, a program error, or a failed refuel | manual | Needs someone to press START |
| Demand mode: power not wanted | idle | Restarts by itself when power is wanted; no alarm |

An automatic restart after a fault needs all of these:
- AUTO is on;
- the reactor is cool;
- coolant is monitored and at the restart level;
- there is 1.5 times the graphite the blueprint needs (at most 64);
- the removed fuel is still in the dump chest.

Once those conditions have held for 15 seconds, the fuel goes back. After 3 automatic restarts in 10 minutes, someone has to press START.

The shutdown is saved to disk, so a reboot or a chunk reload comes back still shut down. If the program itself stops, the permit turns off and the alarm turns on.

## Demand mode

Turn it on with the **DEMAND** button. The reactor idles when its power isn't needed. Idling works like a shutdown without the alarm.

- **With energy storage** (Mekanism Energy Cubes or Induction Matrix ports): the reactor idles once storage has been at **95% or more** for 5 seconds. It restarts at **30% or less**. In between, it stays as it is.
  - Every cube and induction port on the network is found once and remembered. To change the list later, set it by hand:
    ```
    set reactor.energyStores advancedEnergyCube_0,inductionPort_0
    set reactor.energyIdleAt 90
    set reactor.energyWakeAt 40
    ```
  - All the stores count as one total. If any of them can't be read, the reactor neither idles nor restarts because of energy, and the screen shows a warning.
- **Without energy storage:** the reactor idles when the Stressometer shows 5% or less of the SU in use for 60 seconds. SU can't be measured while the reactor is off, so it restarts every 5 minutes to check again.
- **In both cases:** a redstone signal on the left side keeps the reactor running or wakes it up.

## Screen and buttons

The screen has three labelled sections:
- **Reactor:** heat, the shutdown point, estimated output, and a small heat graph.
- **Supply:** fuel, graphite and coolant, with time left once usage has been measured.
- **Power:** energy stored, the rate (or in/out with an Induction Matrix), and SU used / produced.

Below the sections are graphs:
- **SU:** used SU as bars, with produced SU as a green mark.
- **Energy:** what goes in and out with an Induction Matrix. With cubes only, the net rate is shown instead: green above the line while charging, red below while draining.

| Button | Key | What it does |
|---|---|---|
| STOP | S | Shuts down at once and needs someone to restart. |
| START | R | Restarts after any shutdown, once heat, graphite and coolant allow it. |
| RESET | M | Clears a shutdown without returning fuel, when the reactor is cool. Use it when the removed fuel is no longer on record. |
| AUTO | A | Turns automatic restarts after faults on or off. |
| DEMAND | D | Turns demand mode on or off. |
| LOG | L | Shows the last events (also in `reactor_log.txt`). |
| UPDATE | U | Downloads the latest version from GitHub. Only works while shut down with the fuel removed. |

STOP acts immediately. The other buttons take effect at the next safety check, every 0.25 seconds.

## Other settings

| Setting | Meaning |
|---|---|
| `reactor.dumpChest` | **Required.** The chest that receives fuel during a shutdown. |
| `reactor.supplyChest` | Refills a Rod Input from this chest when it drops to 32 rods or fewer. Fuel is only added while ARMED; graphite is added at any time. |
| `reactor.coolantTank` | The supply tank, used when the Fluid Inputs have no modems. |
| `reactor.energyStores` | The energy storage for demand mode. The older `reactor.energyCube` is still read. |
| `reactor.energyIdleAt` / `reactor.energyWakeAt` | The idle and restart levels, as `95` or `0.95`. |
| `reactor.webhook` | A Discord webhook URL for alerts. The server must allow HTTP. |

Other values are in `src/config.lua`. Those include the heat limits, which must match `[ReactorHeat]` in `config/createnuclear-server.toml`, and the coolant levels and redstone sides.

## Updating

1. Press **STOP**.
2. Press **UPDATE**. The computer downloads `startup.lua` from `main`, checks it, keeps the old file as `startup.old`, and reboots still shut down.
3. Press **START**.

## Development

The program is written in `src/`, one file per topic. `tools/build.py` joins them into `startup.lua`, because the computer runs and downloads a single file. The joined files share one scope, so a file can only use what an earlier file defines.

| File | What it holds |
|---|---|
| `config.lua` | header, settings, CONFIG |
| `state.lua` | shared state, shutdown kinds, histories |
| `log.lua` | event log and alert queue |
| `latch.lua` | modes, `trip`, the saved shutdown |
| `sensors.lua` | reactor, Rod Inputs, coolant, dump chest |
| `shutdown.lua` | moving fuel out |
| `energy.lua` | Energy Cubes and Induction Matrix ports |
| `demand.lua` | when to idle and wake |
| `restart.lua` | refuelling and restart rules |
| `safety.lua` | button queue, the safety check |
| `telemetry.lua` | supply, SU and energy readings |
| `refill.lua` | topping up the Rod Inputs |
| `alerts.lua` | Chat Box and webhook |
| `update.lua` | download from GitHub |
| `display.lua` | what the screen shows |
| `screen.lua` | drawing, buttons, input |
| `main.lua` | start-up |

```
python tools/build.py                  # after changing src/
pip install -r tests/requirements.txt
python tests/run.py                    # run the scenarios
python tests/run.py --preview          # draw the screen as text
```

`tests/run.py` fails if `startup.lua` was not rebuilt. See [tests/README.md](tests/README.md).
