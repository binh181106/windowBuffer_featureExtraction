//Copyright (C)2014-2026 GOWIN Semiconductor Corporation.
//All rights reserved.
//File Title: Timing Constraints file
//Tool Version: V1.9.11.03 Education 
//Created Time: 2026-11-26 18:08:49
create_clock -name sys_clk -period 10 -waveform {0 5} [get_ports {sys_clk}]
