# Translate data file to 8-bank contiguous hex files
# to be directly read by weight buffer

from pathlib import Path

DATA = Path("../Final Project Description and Data Description/data")
OUTPUT = Path("../mem")

# (file name, oc, dot_length)
LAYERS = [
    ("conv1", 32, 25),
    ("conv2", 64, 288),
    ("conv3", 64, 576),
    ("conv4", 128, 576)
]

OUTPUT.mkdir(exist_ok=True)

conv = [bytearray(16384) for _ in range(8)]
fc = [bytearray(256) for _ in range(8)]
row_base = 0

# write conv data
for name, channels, dot_length in LAYERS:
    raw = (DATA / "parameters" / (name + ".dat")).read_bytes()

    for oc in range(channels):
        bank = oc % 8
        row = row_base + (oc // 8) * dot_length
        start = oc * dot_length
        conv[bank][row:row + dot_length] = raw[start:start + dot_length]

    row_base += (channels // 8) * dot_length

# write fc data
raw = (DATA / "parameters/fc.dat").read_bytes()
for oc in range(10):
    bank = oc % 8
    row = (oc // 8) * 128
    fc[bank][row:row+128] = raw[oc * 128 : (oc + 1) * 128]

for bank in range(8):
    for name, values in [
        ("conv", conv[bank]),
        ("fc", fc[bank])
    ]:
        path = OUTPUT / f"{name}_bank{bank}.mem"
        # a negative int8 keeps its original 2's complement byte
        # for example, -1 is written as ff
        path.write_text("".join(f"{value:02x}\n" for value in values))