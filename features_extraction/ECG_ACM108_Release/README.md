# ECG_ACM108_Release — Hệ thống phân loại ECG + Stream sóng 360 Hz (AD8232 + ACM108 + Gowin ACG525)

Thư mục độc lập chứa toàn bộ RTL, IP Gowin, file ràng buộc, trọng số AI, testbench và công cụ PC vẽ sóng ECG thời gian thực.

## 1. Kiến trúc luồng xử lý

```text
AD8232 -> ACM108 (8-bit ADC @ 1 MHz)
       -> adc_interface_acm108   (lấy trung bình 16 mẫu, decimate về 360 Hz)
       -> window_buffer          (Gowin_SDPB 512x8, overlap 50%, trừ baseline & scale signed)
       -> feature_extraction_v2  (12 đặc trưng Q4.12 + RR interval)
       -> hr_top                 (MLP 12->8->4 với Gowin_DPB nạp sẵn weight.mi)
       -> control_fsm / apb_slave_if / demo_apb_seq
       -> ecg_uart_packetizer -> uart_tx (115200 bps 8N1)
            ├── TYPE 0x02 (7 byte @ 360 Hz): mẫu sóng ECG raw + scaled
            └── TYPE 0x01 (33 byte / cửa sổ): 12 đặc trưng + class_code AI + flags
```

## 2. Giao thức UART gửi về máy tính (`115200 bps, 8N1`)

Mọi gói đều bắt đầu bằng `0xE7 0xA5` và kết thúc bằng `checksum = sum(byte[2..cuối-1]) & 0xFF`:

1. **Gói mẫu sóng ECG (`TYPE = 0x02`, 7 byte — gửi liên tục 360 gói/giây):**
   `[0xE7, 0xA5, 0x02, 0x02, raw_adc(u8), scaled_ecg(s8), chk]`
   * `raw_adc`: giá trị ADC 8-bit (`0..255`) từ ACM108.
   * `scaled_ecg`: giá trị có dấu (`-128..+127`) sau khi trừ `BASELINE_OFFSET` và dịch `SCALE_SHIFT`.
2. **Gói kết quả AI (`TYPE = 0x01`, 33 byte — gửi mỗi cửa sổ ~0.71 giây):**
   `[0xE7, 0xA5, 0x01, 28, win_index(u16), f0..f11(12×s16 Q4.12), class_code(u8), flags(u8), chk]`

## 3. Sơ đồ chân (ACG525 + ACM108)

| Tín hiệu | Chiều | Chân FPGA | Ghi chú |
|---|---|---|---|
| `sys_clk` | Input | `T9` | 50 MHz |
| `key0_n` | Input | `B16` | Reset mức thấp (`PULL_MODE=UP`) |
| `uart_txd` | Output | `V8` | 115200 bps 8N1 |
| `status_led[3:0]` | Output | `A9, B9, C14, D14` | LED0: heartbeat, LED1: đã gửi gói AI, LED2–3: `class_code` |
| `adc_clk` | Output | `K13` | 1 MHz cấp ra ACM108 |
| `adc_data_in[7:0]` | Input | `K12, K14, J13, K16, K15, H14, H13, F17` | Từ bit `[7]` xuống `[0]` |

## 4. Mở trên Gowin EDA & tinh chỉnh mạch thật

1. Mở [ECG_ACM108.gprj](ECG_ACM108.gprj) bằng Gowin EDA, đặt **Top Module** là `top_ecg_acm108_board`.
2. Chạy **Synthesize** → **Place & Route** (kiểm tra `WNS >= 0` ở 50 MHz) rồi nạp bitstream xuống board.
3. Khi gắn AD8232 + ACM108 thật, có thể chỉnh `BASELINE_OFFSET` (`169`), `SCALE_SHIFT` (`2`), `ECG_THRESHOLD` (`16'd2`) trong `src/top_ecg_acm108_board.v`.

## 5. Xem đồ thị nhịp tim & kết quả AI trên PC

Cần Python + `pyserial` (+ `matplotlib` & `numpy` để vẽ đồ thị):
```powershell
python pc_ecg_monitor_v2.py --port COM6
python pc_ecg_monitor_v2.py --port COM6 --save-prefix ecg_capture
python pc_ecg_monitor_v2.py --self-test
```

## 6. Chạy mô phỏng kiểm tra bằng ModelSim

```powershell
cd ECG_ACM108_Release
vlib sim/_verify_work
vlog -vlog01compat -lint -work sim/_verify_work src/adc_interface_acm108.v src/window_buffer.v src/feature_extraction_v2.v src/hr_top.v src/control_fsm.v src/apb_slave_if.v src/demo_apb_seq.v src/ecg_uart_packetizer.v src/uart_tx.v src/top_ecg_system.v src/top_ecg_acm108_board.v
vlog -sv -work sim/_verify_work src/gowin_sdpb/gowin_sdpb.v src/gowin_dpb/gowin_dpb.v sim/tb_top_ecg_system.sv
vsim -c sim/_verify_work.tb_top_ecg_system -do "onerror {quit -code 1 -f}; run -all; quit -code 0 -f"
```
