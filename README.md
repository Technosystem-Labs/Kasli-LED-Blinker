# Kasli LED Blinker

A minimal [Migen](https://github.com/m-labs/migen) gateware design for the
[Sinara Kasli v2.0](https://github.com/sinara-hw/Kasli) FPGA carrier board:
it brings up the 125 MHz `clk125_gtp` MGT reference clock as the design's
system clock and blinks all three `user_led`s at an exact 5 Hz.

It's also a template for the Nix-based toolchain around a design like this:
building the bitstream with Vivado, and loading it onto the board over its
onboard FTDI JTAG adapter with OpenOCD — both wired up as a Nix flake.

## Requirements

- Linux
- [Nix](https://nixos.org/download) with flakes enabled
- A Kasli v2.0 connected over USB (its onboard FTDI JTAG adapter, not an
  external programmer)
- Only for building gateware yourself: a local
  [Vivado](https://www.xilinx.com/support/download.html) install (see
  [Building the gateware](#building-the-gateware) below)

## Quick start: flash the pre-built bitstream

No Vivado required — this uses the bitstream already committed to
[`firmware/kasli_led_blink.bit`](firmware/kasli_led_blink.bit):

```
nix run .#load-prebuilt
```

Watch the three `USER_LED`s on the board start blinking at 5 Hz.

This does a **volatile** load into the FPGA's configuration RAM over JTAG —
it does not touch the SPI flash, so the board reverts to whatever was
flashed before on the next power cycle. That's intentional: it's meant for
fast iteration, not deployment.

If OpenOCD can't open the USB device, see
[Troubleshooting: USB permissions](#usb-permissions).

## The gateware

[`kasli_led_blink.py`](kasli_led_blink.py) is the whole design. The
interesting part is the clock: `clk125_gtp` is a *dedicated GTP transceiver
reference-clock pin* (F10/E10 on Kasli v2.0), not a regular fabric-clock
pin, so it can't be brought in with a plain `IBUFDS`. The design buffers it
with `IBUFDS_GTE2` (the GTP quad's refclk buffer) and routes that through a
`BUFG` to get an ordinary 125 MHz `sys` clock domain — the standard 7-series
technique for reusing an MGT refclk as a system clock without touching the
transceiver's serial logic. A 24-bit counter then divides it down to an
exact 5 Hz toggle on all three `user_led` pins.

The platform pin definitions come from Migen's own
[`migen.build.platforms.sinara.kasli`](https://github.com/m-labs/migen/blob/master/migen/build/platforms/sinara/kasli.py)
(part `xc7a100t-fgg484-3` for `hw_rev="v2.0"`), pinned in `flake.nix` to a
commit that has Kasli v2.0 support (not yet on PyPI at the time of writing).

## Building the gateware

Vivado is a proprietary, license-gated installer that Nix cannot fetch on
its own. Instead, this flake wraps an **existing local Vivado install**
(installed the normal way, outside Nix) in an
[FHS environment](https://nixos.org/manual/nixpkgs/stable/#sec-fhs-environments)
that supplies the old RHEL-era shared libraries Vivado's bundled binaries
expect. This is the same technique
[ARTIQ's own flake](https://github.com/m-labs/artiq/blob/master/flake.nix) uses.

### Assumed Vivado version and path

The flake assumes Vivado is installed at:

```
/opt/Xilinx/Vivado/2023.2/settings64.sh
```

— the default path Xilinx's installer uses on Linux. **2023.2** is the
version this design was developed and tested against; the gateware itself
has no version-specific requirement beyond supporting the `xc7a100t` part.

To use a different version, edit the `vivadoVersion` line near the top of
`flake.nix`:

```nix
vivadoVersion = "2023.2";
```

Everything else (the FHS environment, the `gateware` package) picks up the
new version automatically. If your install lives somewhere other than
`/opt/Xilinx/Vivado/<version>`, edit `vivadoSettings` right below it instead.

### Build it

```
nix build .#gateware
```

produces `result/kasli_led_blink.bit`. This runs Migen's elaboration and
then Vivado (synthesis → implementation → bitstream) inside the FHS
environment above.

You'll likely need one extra Nix setting for this to work: **the Nix build
sandbox needs to be able to see your Vivado install.** Nix sandboxes builds
into an isolated filesystem view by default, and `/opt/Xilinx` isn't in it
unless you add it. Either:

- add it once, permanently, to your `nix.conf` (usually
  `/etc/nix/nix.conf` or `~/.config/nix/nix.conf`):

  ```
  extra-sandbox-paths = /opt/Xilinx
  ```

  (restart the Nix daemon after editing a system-wide `nix.conf`), or

- pass it per-invocation:

  ```
  nix build .#gateware --option sandbox false
  ```

The FHS wrapper itself also runs a nested sandbox (via `bwrap`) to build
Vivado's library environment. On some systems, `bwrap` fails to nest a
second sandbox inside Nix's own build sandbox (`bwrap: Creating new
namespace failed: ...`) — if you hit that even with `/opt/Xilinx`
allow-listed, `--option sandbox false` also works around it.

### Load what you just built

```
nix run .#load-build --option sandbox false
```

builds `gateware` (if needed) and loads the result straight onto the board.
Unlike `load-prebuilt`, this always reflects your current source tree — use
it as the starting point if you extend this design (add EEM I/O, other
Sinara peripherals, etc.) rather than re-committing a binary each time.

### Regenerating the committed bitstream

After changing `kasli_led_blink.py`, once you're happy with a build:

```
nix build .#gateware
cp result/kasli_led_blink.bit firmware/kasli_led_blink.bit
git add firmware/kasli_led_blink.bit
```

so that `load-prebuilt` (and anyone cloning the repo without Vivado) picks
up the new version.

## Flake reference

| Command | Needs Vivado? | What it does |
|---|---|---|
| `nix run .#load-prebuilt` | No | Loads `firmware/kasli_led_blink.bit` (committed to the repo) |
| `nix run .#load-build` | Yes | Builds `gateware` from current source and loads the result |
| `nix run .#load-kasli -- <path.bit>` | No | Generic loader for any bitstream path you already have |
| `nix build .#gateware` | Yes | Builds the bitstream, output at `result/kasli_led_blink.bit` |
| `nix run .#vivado` | Yes | Drops into an FHS-wrapped `vivado` (e.g. the GUI) |
| `nix develop` | No | Shell with `openocd`, `usbutils`, `load-kasli` on `PATH` |
| `nix develop .#gateware` | Yes | Shell with Vivado (FHS) + Python/Migen on `PATH` |

`load-kasli` also accepts extra arguments, passed straight through as
OpenOCD `-c` commands — useful for selecting one adapter when several are
plugged in:

```
nix run .#load-kasli -- firmware/kasli_led_blink.bit 'adapter usb location 1:8'
```

## Troubleshooting

### USB permissions

Kasli's onboard JTAG adapter is an FT4232H ("Quad RS232-HS", USB VID:PID
`0403:6011`), with the JTAG chain on MPSSE channel 0 — matched by OpenOCD's
upstream `board/kasli.cfg`, which ships in nixpkgs' `openocd` package
(no vendored config needed).

Confirm the board enumerates:

```
nix develop
lsusb | grep 0403:6011
```

If OpenOCD can't claim the device, install its udev rules once and re-plug
the board:

```
sudo cp $(nix build .#openocd --print-out-paths)/share/openocd/contrib/60-openocd.rules /etc/udev/rules.d/
sudo udevadm control --reload-rules && sudo udevadm trigger
sudo usermod -aG plugdev $USER   # then log out/in
```

### Multiple JTAG adapters

Select one explicitly (see the `load-kasli` example above), or unplug the
others.
