# Stream dữ liệu FFT và Hình ảnh qua Ethernet trên FPGA

**Báo cáo Thực tập cơ sở 2:** [Bao_cao_TTCS2.pdf](https://cdn.jsdelivr.net/gh/Vanhnttt/TTCS2@main/Bao_cao_TTCS2.pdf)

Dự án thiết kế hệ thống tính phổ FFT 1024 điểm và truyền dữ liệu phổ, hình ảnh từ kit Digilent Arty A7-35T về máy tính qua cổng Ethernet 100 Mbps dùng giao thức UDP.

## Sơ đồ liên kết các khối

```mermaid
flowchart LR
    CLK["clk_rst_gen<br/>100 MHz / 25 MHz"] --> NCO["nco_sine_gen<br/>Sóng sin 1024 mẫu"]
    NCO --> FFT["fft_1024_rtl<br/>FFT Radix-2 DIT"]
    FFT --> CDC["Chunk BRAM<br/>Đệm CDC 100M/25M"]
    IMG["img_stream_gen<br/>Ảnh 64x64 / Logo KMA"] --> CDC
    CDC --> ETH["eth_udp_mii_tx<br/>Ethernet II / IPv4 / UDP"]
    CRC["eth_crc32<br/>IEEE 802.3 FCS"] <--> ETH
    ETH --> PHY["PHY TI DP83848J<br/>MII 4-bit 25 MHz"]
    PHY --> PC["PC Python<br/>UDP :8080"]
```

## Chức năng các khối chính

- **`clk_rst_gen.v`**: Dùng MMCM tạo xung hệ thống 100 MHz và xung tham chiếu 25 MHz cấp cho chip PHY, giữ reset PHY 10 ms rồi chờ đường truyền 100 Mbps ổn định.
- **`nco_sine_gen.v`**: Sinh sóng sin 1024 mẫu (128 chu kỳ nguyên, biên độ 12.000) xuất theo chuẩn AXI4-Stream vào lõi FFT.
- **`fft_1024_rtl.v`**: Lõi FFT 1024 điểm Radix-2 DIT tại chỗ dùng RAM hai cổng đơn, ROM 512 hệ số xoay Q1.14 (`fft_twiddle_rom.mem`) và DSP48E1, hệ số chia tổng 1/2048 chống tràn.
- **`img_stream_gen.v`**: Phát ảnh xám động `64×64` và ảnh màu Logo KMA `128×128` RGB24 lưu sẵn trong 16 khối BRAM .
- **`eth_udp_mii_tx.v` & `eth_crc32.v`**: Đóng gói khung Ethernet II, IPv4 (tính tổng kiểm RFC 791), UDP cổng `8080`, tiêu đề ứng dụng 20 byte, tính mã CRC-32 song song 4-bit và phát ra giao diện MII ở 25 MHz.
- **`top_fft_eth_rtl.v`**: Tích hợp các khối, đồng bộ hai miền xung nhịp 100 MHz và 25 MHz qua bộ đệm Chunk BRAM 256×32-bit, xử lý công tắc `SW0..SW3`, nút `BTN0` và 4 đèn `LED0..LED3`.

## Cấu trúc thư mục

- `rtl/`: Mã nguồn Verilog và tệp khởi tạo ROM (`.mem`).
- `constraints/`: Ràng buộc chân và xung nhịp cho Arty A7-35T (`arty_a7_35t_rtl.xdc`).
- `sim/`: Testbench mô phỏng toàn hệ thống (`tb_top_system.sv`).
- `scripts/`: Script dựng dự án, nạp FPGA và tạo tệp `.mem`.
- `pc_software/`: Chương trình Python thu nhận phổ FFT (`fft_dashboard.py`), nhận ảnh (`receive_image.py`) và đo tốc độ (`test_udp_speed.py`).
- `Bao_cao_TTCS2.pdf`: Báo cáo Thực tập cơ sở 2.
- `top_fft_eth_rtl.bit`: Tệp bitstream biên dịch sẵn để nạp lên kit.

## Cách chạy nhanh

1. Nối cáp mạng từ Arty A7-35T sang máy tính và đặt IP tĩnh `192.168.1.100 / 255.255.255.0`.
2. Cài thư viện Python (`pip install -r pc_software/requirements.txt`) rồi chạy `fft_dashboard.py` hoặc `receive_image.py`.
3. Nạp `top_fft_eth_rtl.bit` lên FPGA qua Vivado Hardware Manager.
4. Gạt `SW[1:0]` chọn chế độ (`00`: FFT, `01`: ảnh xám `64×64`, `10`: ảnh màu Logo KMA `128×128`), `SW[2]` chọn tốc độ chuẩn/Turbo, `SW[3]` chọn gửi theo đợt/liên tục, rồi nhấn `BTN0` để phát.

## Video demo kết quả

- Xem video chạy thực tế trên bo mạch Digilent Arty A7-35T: [Google Drive — Video sản phẩm](https://drive.google.com/drive/folders/1Jy42_CPNDldgpSgS7Kp83WfarJnvk5bb?usp=drive_link)
