// Timing Constraints for ECG_Arduino_512 (ACG525 GW5A-LV25UG324C2/I1)
// 10 ns target (100 MHz constraint gives 2x timing margin for 50 MHz board clock)
create_clock -name sys_clk -period 10 -waveform {0 5} [get_ports {sys_clk}]
