{
  description = "Kasli LED Blinker: gateware + JTAG loading for Kasli v2.0";

  # ---------------------------------------------------------------------
  # Kasli's onboard JTAG adapter is an FT4232H ("Quad RS232-HS", USB
  # VID:PID 0403:6011) with the JTAG chain wired to MPSSE channel 0.
  # OpenOCD has shipped a matching board file (tcl/board/kasli.cfg)
  # upstream since before the 0.12.0 release, so nixpkgs' stock openocd
  # (built with FTDI/libftdi1 support) is all that's needed to load
  # gateware -- no vendored config or custom build.
  #
  # Building gateware from source needs Vivado, which is a proprietary,
  # license-gated installer that cannot be fetched by Nix. Instead this
  # flake wraps an existing local Vivado install (installed the normal
  # way, outside Nix) in an FHS environment that supplies the old
  # RHEL-era shared libraries Vivado's bundled binaries expect. This is
  # the same technique ARTIQ's own flake uses:
  # https://github.com/m-labs/artiq/blob/master/flake.nix
  # ---------------------------------------------------------------------

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = { self, nixpkgs, flake-utils }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs { inherit system; };

        # --- Vivado version -------------------------------------------
        # Assumed Vivado install: /opt/Xilinx/Vivado/<vivadoVersion>/settings64.sh
        # (the default path Xilinx's own installer uses on Linux).
        # To use a different version, change this one line -- everything
        # else (the FHS env, the "build" package) picks it up automatically.
        # The gateware itself only needs whatever Vivado version supports
        # the xc7a100t part; 2023.2 is what this flake was developed and
        # tested against.
        vivadoVersion = "2023.2";
        vivadoSettings = "/opt/Xilinx/Vivado/${vivadoVersion}/settings64.sh";

        # Runtime libraries Vivado's bundled binaries (built against an
        # old RHEL/CentOS userland) need but won't find on NixOS/most
        # modern distros. Taken from ARTIQ's flake.nix.
        vivadoDeps = pkgs: with pkgs; let
          ncurses' = ncurses5.overrideAttrs (old: {
            configureFlags = old.configureFlags ++ [ "--with-termlib" ];
            postFixup = "";
          });
        in [
          libxcrypt-legacy
          (ncurses'.override { unicodeSupport = false; })
          zlib
          libuuid
          xorg.libSM
          xorg.libICE
          xorg.libXrender
          xorg.libX11
          xorg.libXext
          xorg.libXtst
          xorg.libXi
          freetype
          fontconfig
          hostname
        ];

        # `nix run .#vivado` / `nix develop .#gateware` drop you into an
        # FHS shell with Vivado's own settings64.sh already sourced.
        # Note: no "set -e" here. Vivado's settings64.sh sources several
        # per-tool sub-scripts (Vitis, Model_Composer, DocNav, ...); on an
        # install missing one of those optional components, the matching
        # sub-script won't exist and "set -e" would abort before Vivado's
        # own environment gets set up.
        vivado = pkgs.buildFHSEnv {
          name = "vivado";
          targetPkgs = vivadoDeps;
          profile = "source ${vivadoSettings}";
          runScript = "vivado";
        };

        # Migen, pinned to a commit known to have Kasli v2.0 support
        # (migen.build.platforms.sinara.kasli). Not yet released to
        # PyPI at the time of writing (PyPI's 0.9.2 predates v2.0).
        #
        # Built for python312 specifically: migen's ClockDomain() infers
        # its name by inspecting the caller's source line, which breaks
        # under python3.14 (nixpkgs' current default python3).
        migen = pkgs.python312Packages.buildPythonPackage {
          pname = "migen";
          version = "unstable-2026-08-13";
          src = pkgs.fetchFromGitHub {
            owner = "m-labs";
            repo = "migen";
            rev = "e19524c963a8342952840983047557707fbe0b6a";
            sha256 = "sha256-oDC8yWzJbCNMYeDiBTR6V9MUYvdDp1MArIfLmTwycRY=";
          };
          pyproject = true;
          build-system = [ pkgs.python312Packages.setuptools ];
          propagatedBuildInputs = [ pkgs.python312Packages.colorama ];
        };

        pythonEnv = pkgs.python312.withPackages (ps: [ migen ]);

        # `nix build .#build`: elaborates kasli_led_blink.py with Migen and
        # runs it through Vivado (synthesis -> implementation -> bitstream)
        # using the FHS-wrapped Vivado above. Needs a local Vivado install
        # at $vivadoSettings, and the Nix sandbox needs to be able to see
        # it -- see README.md for the one-line nix.conf change this requires.
        gateware = pkgs.stdenv.mkDerivation {
          pname = "kasli-led-blink-gateware";
          version = "0.1.0";
          src = ./.;
          nativeBuildInputs = [ pythonEnv vivado ];
          buildPhase = ''
            runHook preBuild
            python3 kasli_led_blink.py
            runHook postBuild
          '';
          installPhase = ''
            mkdir -p $out
            cp build/kasli_led_blink.bit $out/
          '';
        };

        # Generic loader: `load-kasli <bitstream> [extra openocd -c cmds...]`.
        # Used directly for ad hoc bitstreams, and as the basis for the two
        # fixed-bitstream apps below.
        mkLoader = { name, bitstreamExpr }:
          pkgs.writeShellApplication {
            inherit name;
            runtimeInputs = [ pkgs.openocd ];
            text = ''
              bitstream="${bitstreamExpr}"
              if [ ! -f "$bitstream" ]; then
                echo "error: bitstream not found: $bitstream" >&2
                exit 1
              fi

              extra_cmds=()
              for cmd in "$@"; do
                extra_cmds+=(-c "$cmd")
              done

              # Volatile load into FPGA configuration RAM over JTAG (pld
              # device 0, created by cpld/xilinx-xc7.cfg, sourced from
              # board/kasli.cfg). Does not touch the SPI flash, so it is
              # lost on power-cycle -- exactly what you want for iterating.
              set -x
              exec openocd \
                -f board/kasli.cfg \
                -c "gdb_port disabled" \
                -c "tcl_port disabled" \
                -c "telnet_port disabled" \
                "''${extra_cmds[@]}" \
                -c "init" \
                -c "pld load 0 {$bitstream}" \
                -c "exit"
            '';
          };

        load-kasli = pkgs.writeShellApplication {
          name = "load-kasli";
          runtimeInputs = [ pkgs.openocd ];
          text = ''
            bitstream=''${1:-firmware/kasli_led_blink.bit}
            shift || true

            if [ ! -f "$bitstream" ]; then
              echo "error: bitstream not found: $bitstream" >&2
              echo "usage: load-kasli [path/to/gateware.bit] [extra openocd -c commands...]" >&2
              exit 1
            fi
            bitstream=$(readlink -f "$bitstream")

            extra_cmds=()
            for cmd in "$@"; do
              extra_cmds+=(-c "$cmd")
            done

            set -x
            exec openocd \
              -f board/kasli.cfg \
              -c "gdb_port disabled" \
              -c "tcl_port disabled" \
              -c "telnet_port disabled" \
              "''${extra_cmds[@]}" \
              -c "init" \
              -c "pld load 0 {$bitstream}" \
              -c "exit"
          '';
        };

        # Always loads the bitstream committed to this repo (firmware/).
        # Baked in as a Nix store path, so it works with no Vivado install
        # and regardless of the caller's working directory.
        load-prebuilt = mkLoader {
          name = "load-prebuilt";
          bitstreamExpr = "${self}/firmware/kasli_led_blink.bit";
        };

        # Loads whatever the "gateware" package currently produces. Building
        # it requires Vivado (see README) -- use this as the starting point
        # for further gateware development, since it always reflects the
        # current source rather than the committed snapshot.
        load-build = mkLoader {
          name = "load-build";
          bitstreamExpr = "${gateware}/kasli_led_blink.bit";
        };
      in
      {
        packages = {
          inherit (pkgs) openocd;
          inherit vivado gateware load-kasli;
          default = load-kasli;
        };

        apps = {
          default = {
            type = "app";
            program = "${load-kasli}/bin/load-kasli";
          };
          load-prebuilt = {
            type = "app";
            program = "${load-prebuilt}/bin/load-prebuilt";
          };
          load-build = {
            type = "app";
            program = "${load-build}/bin/load-build";
          };
          vivado = {
            type = "app";
            program = "${vivado}/bin/vivado";
          };
        };

        devShells = {
          default = pkgs.mkShell {
            packages = [ pkgs.openocd pkgs.usbutils load-kasli ];
            shellHook = ''
              echo "openocd: $(openocd --version 2>&1 | head -1)"
              echo "Kasli onboard FTDI: FT4232H 'Quad RS232-HS', VID:PID 0403:6011, JTAG on MPSSE channel 0"
              echo
              echo "  lsusb | grep 0403:6011      # confirm the board enumerates"
              echo "  load-kasli firmware/kasli_led_blink.bit"
              echo
              echo "If openocd can't claim the USB device, install udev rules once:"
              echo "  sudo cp ${pkgs.openocd}/share/openocd/contrib/60-openocd.rules /etc/udev/rules.d/"
              echo "  sudo udevadm control --reload-rules && sudo udevadm trigger"
              echo "  sudo usermod -aG plugdev \$USER   # then log out/in"
              echo
              echo "Multiple JTAG adapters plugged in? Select one with:"
              echo "  load-kasli firmware/kasli_led_blink.bit 'adapter usb location 1:8'"
            '';
          };

          # For gateware development: Vivado (FHS-wrapped) + Migen.
          gateware = pkgs.mkShell {
            packages = [ vivado pythonEnv ];
            shellHook = ''
              echo "Vivado ${vivadoVersion} (via FHS env, expects ${vivadoSettings})"
              echo "  python3 kasli_led_blink.py    # elaborate + run Vivado, writes build/kasli_led_blink.bit"
            '';
          };
        };
      });
}
