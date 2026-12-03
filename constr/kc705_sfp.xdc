## =============================================================================
## kc705_sfp.xdc -- pins verified against the KC705 master XDC (UG810 App. C)
## Port names = rtl/top.v
## =============================================================================

## 200 MHz system clock (LVDS, bank 33)
set_property -dict {PACKAGE_PIN AD12 IOSTANDARD LVDS} [get_ports sysclk_p]
set_property -dict {PACKAGE_PIN AD11 IOSTANDARD LVDS} [get_ports sysclk_n]
create_clock -name sysclk -period 5.000 [get_ports sysclk_p]

## I2C main bus -> PCA9548 (U49) -> CH4 = SFP. Bank 15, 2.5 V. Board has pull-ups.
set_property -dict {PACKAGE_PIN L21 IOSTANDARD LVCMOS25} [get_ports iic_sda]
set_property -dict {PACKAGE_PIN K21 IOSTANDARD LVCMOS25} [get_ports iic_scl]
set_property -dict {PACKAGE_PIN P23 IOSTANDARD LVCMOS25} [get_ports iic_mux_reset_b]

## USB-UART (CP2103). Board net USB_RX = FPGA TX output (named from the CP2103 side)
set_property -dict {PACKAGE_PIN K24 IOSTANDARD LVCMOS25} [get_ports uart_tx]

## User LED 0 (GPIO_LED_0_LS), bank 1.5 V
set_property -dict {PACKAGE_PIN AB8 IOSTANDARD LVCMOS15} [get_ports led0]

## Slow asynchronous I/O -- no timing relationship needed
set_false_path -to [get_ports {iic_sda iic_scl iic_mux_reset_b uart_tx led0}]
set_false_path -from [get_ports {iic_sda iic_scl}]
