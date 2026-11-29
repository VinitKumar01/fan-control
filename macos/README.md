# macfan - fan control for Apple Silicon MacBooks

Native Swift, talks to the SMC through IOKit. No kext, daemon or dependencies.
Developed against a MacBook Pro `Mac17,9` (M5 Pro, 2 fans, about 2300-7800 RPM).
Other models are untested.

## Build and install

    make            # needs Xcode or the Command Line Tools
    make install    # root-owned copy in /usr/local/bin

## Use

    macfan                      # status, no sudo
    sudo macfan test            # 15 s full-speed check, run this first
    sudo macfan max             # full speed until Ctrl-C
    sudo macfan 70              # 70% of the min-max range
    sudo macfan curve           # 50 C = min, 80 C = max
    sudo macfan curve 45 75     # more aggressive
    sudo macfan max --for 30m   # time limited
    sudo macfan auto            # stop macfan, return to macOS control

Manual control lasts only while `macfan` runs.

## Tested on

MacBook Pro `Mac17,9` (M5 Pro), macOS 27.0.1.

- Passed on hardware with `hwtest.sh`: fixed 50%, max, curve mode, Ctrl-C, TERM,
  HUP, `macfan auto`, the `kill -9` guard and second-instance refusal.
- Sleep/wake passed by hand: `max` running, lid closed for 40 s, both fans back
  at about 7800 RPM when checked after waking. The script's `--sleep` step has
  not been run to completion.
- The 95 C override was checked only as a logic test, not on hardware.

To repeat the checks (loud, a few minutes):

    make
    sudo ./hwtest.sh            # add --sleep to include a scheduled sleep/wake

The script expects this model's RPM range (50% = 5071, max = 7826); adjust those
numbers on other Macs.

## Safety behaviour

- Auto mode is restored on Ctrl-C, closed terminal, TERM, errors, and by a guard
  child if the process crashes or is killed with SIGKILL. If both processes are
  killed, run `sudo macfan auto` or reboot.
- Fans are never set below the hardware minimum.
- Above 95 C any manual setting becomes 100%.
- Exits to auto if sensors vanish, a write is refused, or a fan does not spin up.
- Only one instance can run at a time.
- Settings are re-applied every 2 s, so they return after sleep.

Writing SMC keys is undocumented by Apple and a macOS update can break it. Use at
your own risk. Long periods at full speed add fan wear and noise.
