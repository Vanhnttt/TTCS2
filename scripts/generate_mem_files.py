"""
Generate pure-RTL memory initialization files for D:\Tailieuhoc\TTCS2:
  1. rtl/fft_twiddle_rom.mem : 512 x 32-bit Q1.14 twiddle factors W_1024^k
     - Bits [15:0]  : Re = round(16384 * cos(2*pi*k/1024)) (signed 16-bit)
     - Bits [31:16] : Im = round(-16384 * sin(2*pi*k/1024)) (signed 16-bit)
  2. rtl/img_logo_kma.mem    : 12,288 x 32-bit little-endian packed RGB24 bytes
     - From 128x128 RGB24 Logo KMA (49,152 bytes = 12,288 words)
"""
from pathlib import Path
import math
import struct
import numpy as np

ROOT = Path(r"D:\Tailieuhoc\TTCS2")
RTL_DIR = ROOT / "rtl"
RTL_DIR.mkdir(parents=True, exist_ok=True)


def gen_twiddle_rom():
    out_path = RTL_DIR / "fft_twiddle_rom.mem"
    lines = []
    for k in range(512):
        angle = 2.0 * math.pi * k / 1024.0
        wr = int(round(16384.0 * math.cos(angle)))
        wi = int(round(-16384.0 * math.sin(angle)))
        wr = max(-32768, min(32767, wr))
        wi = max(-32768, min(32767, wi))
        word = ((wi & 0xFFFF) << 16) | (wr & 0xFFFF)
        lines.append(f"{word:08X}")
    out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"Generated {out_path} ({len(lines)} entries, W[0]={lines[0]}, W[256]={lines[256]})")


def gen_logo_rom():
    src_bin = Path(r"D:\Tailieuhoc\Thuc_tap_2\FFT_Python_PC\logo_kma_128x128_rgb.bin")
    raw = src_bin.read_bytes()
    assert len(raw) == 49152, f"Expected 49152 bytes, got {len(raw)}"
    words = struct.unpack("<12288I", raw)
    out_path = RTL_DIR / "img_logo_kma.mem"
    out_path.write_text("\n".join(f"{w:08X}" for w in words) + "\n", encoding="utf-8")
    print(f"Generated {out_path} ({len(words)} words = {len(raw)} bytes)")


if __name__ == "__main__":
    gen_twiddle_rom()
    gen_logo_rom()
