# Project 1: file IO and accelerator integration

## 1. What this delivers

The IO responsibility is **loading images/weights into PL memory and reading
results back**, with an explicit byte-level contract. It does not include the
convolution controller, pooling, quantization, or the compute-side banked buffers.
The existing `agu.v`, `pe_array.v`, and `pe_mac.v` are unchanged.

```text
PC binary files
     |
Vivado Tcl / USB JTAG
     |
Xilinx JTAG-to-AXI master, AXI4-Lite, 32-bit
     |
src/axi_io_bridge.v
     |
word request/response interface
     +-- examples/io_demo_ram.v: 4 KiB loopback storage for board testing
     |
     +-- integration: team's activation/weight/output buffers and address decoder
```

JTAG was chosen for independent bring-up: the repository has no PS software,
DDR/SD setup, or accelerator top-level yet. This path needs neither an OS nor an
SD card. A future PS AXI master can use the same RTL interface; PS software and
AXI interconnect integration are **not included**.

The 4 KiB demonstration is not a full DNN and cannot hold the complete weights.
JTAG/AXI4-Lite is a loading/debug path, not the parallel PE operand path.

## 2. Authoritative input format

Keep the supplied `.dat` files unchanged:

- Raw binary, **one signed int8 value per byte**, two's-complement.
- No header, dimensions, length prefix, separators, or trailing newline.
- Valid assignment values: **-127 through 127**. Preparation rejects `0x80`
  (-128), incorrect lengths, and missing files rather than repairing them.
- `0x00 = 0`, `0x7f = 127`, `0x81 = -127`, `0xff = -1`.
- These bytes are already quantized. Do not normalize or quantize them again.
- `.real.dat` files contain text floating-point references; do **not** send them
  as binary weights or use them as `$readmemh` files.

For a quantized integer `q`, the represented real value is `q * 2^(-Q)`.
Input image Q is 7; intermediate activations and FC output Q are 5.
Weight Q values are 7, 8, 8, 8, 6 for conv1, conv2, conv3, conv4, FC.
Floor/requantization, saturation, and ReLU belong to the computation, not IO.

### Tensor ordering

All indices below are zero-based; all addresses and offsets are **bytes**.

Activations use CHW, with x changing fastest:

```text
index(c, y, x) = (c * H + y) * W + x
```

Convolution weights use OIHW:

```text
index(oc, ic, ky, kx) = ((oc * Cin + ic) * K + ky) * K + kx
```

FC weights use output-major order:

```text
index(oc, ic) = oc * 128 + ic
```

These orders match the existing AGU. No transpose or lane reordering is needed
in the files. Bank mapping inside the accelerator remains the buffer's job.

### Image/reference files

The following sizes apply separately to each `im1` through `im8`.

| Filename | Shape (C,H,W) | Exact bytes |
|---|---:|---:|
| conv1.input.dat | 1,32,32 | 1,024 |
| conv1.output.dat | 32,32,32 | 32,768 |
| conv2.input.dat | 32,16,16 | 8,192 |
| conv2.output.dat | 64,16,16 | 16,384 |
| conv3.input.dat | 64,16,16 | 16,384 |
| conv3.output.dat | 64,8,8 | 4,096 |
| conv4.input.dat | 64,8,8 | 4,096 |
| conv4.output.dat | 128,4,4 | 2,048 |
| fc.input.dat | 128,1,1 | 128 |
| fc.output.dat | 10,1,1 | 10 |

The full network's external input is `conv1.input.dat` (already **32x32**, not a
28x28 MNIST/IDX file). `conv2.input.dat` is after max pooling; `fc.input.dat`
is after average pooling. Intermediate files are golden references, not extra
inputs that need loading for every complete inference.

The final accelerator result must be exactly **10 signed bytes**, class 0
through class 9. No softmax is required. Compare every byte to `fc.output.dat`;
matching only the argmax class is insufficient.

### Packed weights

`prepare_data.tcl` creates `weights.bin` by concatenating the five original
weight files without headers, padding, or reordering.

| File | Shape | Byte offset (decimal / hex) | Bytes |
|---|---|---:|---:|
| conv1.dat | 32,1,5,5 | 0 / 0x00000 | 800 |
| conv2.dat | 64,32,3,3 | 800 / 0x00320 | 18,432 |
| conv3.dat | 64,64,3,3 | 19,232 / 0x04b20 | 36,864 |
| conv4.dat | 128,64,3,3 | 56,096 / 0x0db20 | 73,728 |
| fc.dat | 10,128 | 129,824 / 0x1fb20 | 1,280 |
| End, exclusive | | 131,104 / 0x20020 | |

**Important: the actual total is 131,104 bytes, not 131,072.** A nominal 128 KiB
allocation is 32 bytes too small. This also requires at least 18 address bits
for a single flat byte-addressed weight store.

The table contains offsets within the weight blob, not a complete system
memory map. The team's address decoder selects the physical base. For the AGU:

```text
cfg_weight_base = weight_buffer_base + layer_offset
cfg_input_base  = current_layer_input_buffer_base
```

The hardware backend and AGU must agree on these local byte addresses. If a PS
interconnect supplies a system base address, decode/subtract it explicitly; do
not silently truncate high address bits.

### Simulation `.mem` format

Preparation also creates one **two-digit hexadecimal byte per line**, no
address markers or header. For example:

```text
00
ff
7f
81
```

Use an 8-bit array with `$readmemh`; interpret each element as signed int8:

```verilog
reg signed [7:0] weights [0:131103];
initial $readmemh("C:\\path\\weights.mem", weights);
```

Use an absolute path or copy the generated file into the simulator working
directory. Vivado's simulator does not normally run from the repository root.
Do not feed a raw binary `.dat` into `$readmemh`.

## 3. AXI and buffer-side contract

### AXI4-Lite

`axi_io_bridge` defaults to 32-bit byte addresses and 32-bit data. There are no
bursts or IDs. AW and W may arrive in either order. B and R responses remain
valid/stable until accepted. The bridge can hold one write and one read and
serializes backend requests. Accesses must be four-byte aligned.

Little-endian lane mapping:

```text
memory[A+0] = WDATA[ 7: 0], enabled by WSTRB[0]
memory[A+1] = WDATA[15: 8], enabled by WSTRB[1]
memory[A+2] = WDATA[23:16], enabled by WSTRB[2]
memory[A+3] = WDATA[31:24], enabled by WSTRB[3]
```

Thus file bytes `00 ff 7f 81` become the displayed AXI word `817fff00`.
All 16 strobe combinations are supported, including a zero-strobe no-op.

### Native memory interface

All signals are synchronous to `s_axi_aclk`. `s_axi_aresetn` is active-low and
sampled synchronously by the bridge. Reset the backend with the same reset.

| Signal | Direction relative to bridge | Meaning |
|---|---|---|
| mem_req_valid / mem_req_ready | out / in | Request transfers only when both are 1 on a rising edge |
| mem_req_write | out | 1 = write, 0 = read |
| mem_req_addr | out | Aligned byte address of the four-byte word |
| mem_req_wdata | out | Four byte lanes |
| mem_req_wstrb | out | Enabled write bytes; zero for reads |
| mem_rsp_valid / mem_rsp_ready | in / out | Response transfers only when both are 1 on a rising edge |
| mem_rsp_rdata | in | Read word; ignored for a write acknowledgement |
| mem_rsp_error | in | 1 = failed operation, translated to AXI SLVERR |

The bridge holds a request stable while stalled. The backend must hold a
response stable while stalled. **Every accepted request, including writes and
zero-strobe writes, requires exactly one response.** There is at most one
backend request in flight. A write response must not precede completion of the
enabled writes. An invalid address must return an error, not alias valid RAM.

A backend with a byte-wide write port may serialize the enabled lanes over
several cycles before acknowledging. Reads must assemble four consecutive
bytes in the same order. An immediate response must be held until accepted;
the bridge does not consume a response in the request-handshake cycle.

Reset cancels pending protocol transactions. It does not clear RAM or roll
back already accepted writes; discard/reload a partially transferred tensor.
There is no RTL transaction timeout: an accepted backend operation must
eventually return a response or the system must be reset.

### Identity and sticky fault register

The last aligned address, **0xfffffffc** for the default width, belongs to the
bridge and is never forwarded to the memory backend:

- Read `0x494f0100`: IO interface version 1, no fault.
- Read `0x494f0101`: a backend error or unaligned access has occurred.
- Write bit 0 = 1 with `WSTRB[0] = 1`: clear the sticky fault.
- Reset also clears the fault. Other written bits are ignored.

This is important because the installed **Vivado 2017.4 JTAG API was observed
to return Tcl success even for AXI SLVERR**. The supplied host helpers check
the identity/fault word after every transaction instead of trusting that
return code. They stop on errors. Opening a new session validates the identity,
reports any existing fault, and clears it.

The host scripts target the default 32-bit interface. If changing `ADDR_WIDTH`,
the reserved address is `(2^ADDR_WIDTH)-4`, and the host must be updated too.
File transfers are forbidden from overlapping the status register.

### Ownership and connection to the existing compute modules

The controller must keep computation idle during file loads/readback, or
arbitrate access explicitly. The demo RAM is not a concurrent compute buffer.
The host's last partial-word write uses read/modify/write to preserve the other
bytes (for example, the last two bytes after a 10-byte result). This requires
exclusive ownership and a readable final word.

The AGU requests **16 activations and 8 weights per compute beat** at its
default parameters. A single 32-bit IO port does not satisfy that bandwidth.
The team's banked buffers must provide those parallel operands and pipeline
`req_first`, `req_last`, and lane masks with the memory response into the PE.
Do not copy the demo RAM into every lane: that could break the BRAM budget.

Still required from the accelerator owner:

1. A memory map and banked activation/weight buffers; account for the real
   131,104-byte weights and the assignment's total BRAM limit. Include the
   JTAG/debug IP's internal storage in that budget, and replace (do not retain)
   the demonstration RAM when connecting the real buffers.
2. A controller defining load/compute/readback ownership and start/busy/done.
3. Quantization, ReLU, pooling, and writeback from the 32-bit PE sums.
4. Full-network simulation/golden comparison, performance and final-system STA.

There is deliberately **no inference-start register** in this transport
module. Do not mistake the IO fault register for the DPU controller.

## 4. Reproduce on Windows / Vivado 2017.4

Run PowerShell from the repository root. Adjust the Vivado and dataset paths
on another machine; data is not committed to the repository.

```powershell
$vivado = 'D:\vivado\Vivado\2017.4\bin\vivado.bat'
$data = (Resolve-Path '..\Project1\data').Path

# Validate all 85 original binary tensors; generate simulation files and weights.
& $vivado -mode batch -source '.\scripts\prepare_data.tcl' -tclargs $data '.\build\prepared'

# File conversion/packing, signs, short transfers, and error cases; no board used.
& $vivado -mode batch -source '.\tests\test_io_files.tcl' -tclargs $data

# Self-checking RTL simulation; no board used.
& $vivado -mode batch -source '.\scripts\test_io.tcl'

# Build only. This command does not program the board.
& $vivado -mode batch -source '.\scripts\build_io_demo.tcl'
```

Expected markers: `IO_FILE_TESTS_PASS`, `IO_RTL_TESTS_PASS`, `IO_BUILD_PASS`.
File tests check all 85 tensors byte-for-byte after `.mem` conversion and
word packing, the exact concatenated weight offsets, mock transport lengths
1..12 (including untouched tail bytes), and invalid inputs.

The build uses **AX7350 / xc7z035ffg676-2**, the manual's J14 50 MHz input with
LVCMOS18, and an MMCM to generate 100 MHz. Do not use its pin constraints on
a different board. Output is under `build\io_demo`:

- `io_demo.runs\impl_1\ax7350_io_top.bit`
- `timing_summary.rpt`, `utilization.rpt`, `power.rpt`
- `io_demo.xpr` for opening the demonstration in the GUI

### Explicit, volatile board test

Confirm the board model and the cable serial displayed by Vivado Hardware
Manager. The following command **replaces the currently running PL design**.
It does not write Flash or SD, and the configuration is lost at power-off.

```powershell
$serial = 'YOUR_JTAG_CABLE_SERIAL'
& $vivado -mode batch -source '.\scripts\board_io_test.tcl' `
    -tclargs $data $serial '--program-volatile-demo'
```

The test checks:

- The actual 1,024-byte `im1\conv1.input.dat` through hardware.
- All 800 bytes of `parameters\conv1.dat` through hardware.
- A 10-byte FC reference copied to RAM and back, preserving two sentinel bytes.
- Signed values, binary `0x0a/0x0d/0x1a`, and the last word in the 4 KiB window.
- An out-of-range access surfacing an explicit host error, and recovery after
  clearing the sticky fault.

Expected marker: `IO_BOARD_PASS`. Readback files are saved under
`build\board_readback`. **The FC reference is a loopback payload, not an
inference result.** These tests do not claim to run all eight images through
the neural network, nor do their timings measure DNN performance.

### Interactive file operations

In Vivado's Tcl console, from the repository root, with the demo already
programmed:

```tcl
source {scripts\jtag_io.tcl}
set axi [dpu_io::open_hardware YOUR_JTAG_CABLE_SERIAL]
dpu_io::write_file $axi 0 {..\Project1\data\im1\conv1.input.dat} 1024
dpu_io::read_file $axi 0 1024 {build\image_readback.dat}
dpu_io::close_hardware
```

`write_file` always reads the upload back and compares every byte. An expected
length argument is recommended to reject wrong input files before writing.
`read_file` saves exactly the requested byte count, not padded 32-bit words.

For future full-accelerator integration, use the agreed weight/input/output
base addresses instead. **Do not upload the 131,104-byte `weights.bin` into
this 4 KiB demonstration RAM.** Start computation and wait for completion
through the future controller, then read exactly 10 output bytes.

## 5. Source of the contract

This contract was checked against the locally supplied `Final_project_1.pdf`,
`Data description.pdf`, actual binary file sizes, the AX7350 board manual
(PL clock section), and the current AGU/PE sources. The original dataset and
the teammate's three computation modules have not been modified.

## 6. Verified bring-up results (2026-12-05)

Validation used the connected AX7350 and the installed Vivado 2017.4:

| Check | Result |
|---|---|
| All 85 assignment tensors: size, int8 range, MEM shape, byte/word conversion | PASS |
| Packed weights and all five layer offsets | PASS, 131,104 bytes |
| RTL: independent AW/W, concurrent read/write, stalls, all strobes, boundary/error/reset cases | PASS |
| Board: image + conv1 weights + 10-byte reference round trips, short tail, boundary bytes | PASS |
| Board: error register detects out-of-range access; explicit clear and recovery | PASS |
| Saved image/reference readback files versus originals | Exact byte match |
| Implemented IO demonstration clock | 100 MHz |
| Setup / hold / pulse-width worst slack | +6.548 / +0.045 / +4.232 ns |
| Bus skew constraints | All 8 met; minimum slack +9.418 ns |
| IO demonstration resources, including JTAG/debug infrastructure | 1,220 LUTs, 2,525 registers, 3.5 BRAM tiles, 0 DSPs |

The final board transport test took 4.460 seconds, including its readback and
status checks but excluding programming. This is **not** inference latency or
a performance guarantee. Reports apply to this IO demonstration only, not the
future complete accelerator. `power.rpt` is a vectorless tool estimate, not a
board power measurement.

Final implementation DRC reported no errors and two warnings: unused loads
inside vendor debug logic and absence of PS7 in this intentionally PL-only
demonstration. No warning severity was downgraded. The BRAM asynchronous-control
warning was resolved by making its reset fanout synchronous.

Local transcripts: `build\files_console.txt`, `build\sim_console.txt`,
`build\build_console.txt`, and `build\board_console.txt`. Generated data and
build outputs are ignored by Git and can be regenerated with the commands above.
No Flash/SD image was written, and no changes were pushed to the remote repository.
