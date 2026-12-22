set_property PACKAGE_PIN J14 [get_ports clk_50mhz]
set_property IOSTANDARD LVCMOS18 [get_ports clk_50mhz]
create_clock -name clk_50mhz -period 20.000 [get_ports clk_50mhz]
