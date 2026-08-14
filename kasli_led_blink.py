#!/usr/bin/env python3
"""
Kasli v2.0 - blink all 3 user LEDs at 5 Hz, clocked from clk125_gtp.

clk125_gtp is the 125 MHz differential MGT reference clock (dedicated GTP
quad refclk pins, F10/E10 on Kasli v2.0). It does not connect to a regular
fabric clock pin, so it cannot be brought in with a plain IBUFDS/IBUFGDS.
It is picked up with IBUFDS_GTE2 (the GTP quad's refclk buffer) and routed
into fabric through a BUFG, which is the standard way to reuse an MGT
refclk as an ordinary system clock on 7-series parts.
"""
from migen import *
from migen.build.platforms.sinara import kasli

SYS_CLK_FREQ = 125e6
BLINK_HZ = 5
HALF_PERIOD_CYCLES = int(SYS_CLK_FREQ / (2 * BLINK_HZ))  # 12_500_000 -> 100 ms


class Blinky(Module):
    def __init__(self, platform):
        clk125 = platform.request("clk125_gtp")

        clk125_buf = Signal()
        self.specials += Instance("IBUFDS_GTE2",
            i_CEB=0,
            i_I=clk125.p,
            i_IB=clk125.n,
            o_O=clk125_buf,
            o_ODIV2=Signal(),
        )

        self.clock_domains.cd_sys = ClockDomain()
        self.specials += Instance("BUFG",
            i_I=clk125_buf,
            o_O=self.cd_sys.clk,
        )
        self.comb += self.cd_sys.rst.eq(0)
        platform.add_period_constraint(self.cd_sys.clk, 1e9 / SYS_CLK_FREQ)

        counter = Signal(max=HALF_PERIOD_CYCLES)
        led = Signal()
        self.sync += [
            If(counter == HALF_PERIOD_CYCLES - 1,
                counter.eq(0),
                led.eq(~led),
            ).Else(
                counter.eq(counter + 1),
            ),
        ]

        for i in range(3):
            user_led = platform.request("user_led", i)
            self.comb += user_led.eq(led)


if __name__ == "__main__":
    platform = kasli.Platform(hw_rev="v2.0")
    top = Blinky(platform)
    platform.build(top, build_name="kasli_led_blink")
