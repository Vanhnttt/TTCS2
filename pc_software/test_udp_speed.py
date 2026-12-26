
import socket
import struct
import time

PORT = 8080
EXPECTED_FRAMES = 2000
EXPECTED_CHUNKS = 4
MAGIC = 0x31544646

sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16 * 1024 * 1024)
sock.bind(("0.0.0.0", PORT))
sock.settimeout(1.0)

frames = {}
packets = 0
invalid = 0
duplicates = 0
started = False
last_packet = time.monotonic()
t0 = None

print("UDP SPEED TEST - NO PLOT")
print("Waiting for FPGA...")

while True:
    try:
        data, addr = sock.recvfrom(2048)
        now = time.monotonic()

        if len(data) < 20:
            invalid += 1
            continue

        magic, fid, idx, total, size, offset = struct.unpack(
            "<IIHHII", data[:20]
        )

        if (magic != MAGIC or total != EXPECTED_CHUNKS
                or idx >= total or size != 4096
                or offset != idx * 1024
                or len(data) != 1044):
            invalid += 1
            continue

        if not started:
            t0 = now
            started = True

        last_packet = now

        packets += 1
        mask = frames.get(fid, 0)
        bit = 1 << idx

        if mask & bit:
            duplicates += 1

        frames[fid] = mask | bit

        if packets % 1000 == 0:
            completed = sum(m == 15 for m in frames.values())
            print(f"UDP={packets} COMPLETED={completed}")

        if len(frames) >= EXPECTED_FRAMES and all(
            m == 15 for m in frames.values()
        ):
            break

    except socket.timeout:
        if started and time.monotonic() - last_packet >= 3:
            break

sock.close()

completed = sum(m == 15 for m in frames.values())
elapsed = (last_packet - t0) if (started and last_packet > t0) else 0
received_payload = packets * 1024
mbps = received_payload * 8 / elapsed / 1e6 if elapsed else 0
fps = completed / elapsed if elapsed else 0

print("\n===== FINAL TEST =====")
print("UDP packets:", packets)
print("Completed frames:", completed)
print("Incomplete frames:", len(frames) - completed)
print("Unseen frame IDs:", EXPECTED_FRAMES - len(frames))
print("Invalid packets:", invalid)
print("Duplicate chunks:", duplicates)
print("Elapsed (s):", round(elapsed, 4))
print("Average FPS:", round(fps, 2))
print("Received payload Mbps:", round(mbps, 4))
