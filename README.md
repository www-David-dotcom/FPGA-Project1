# FPGA Project 1

## 1. High-level model results

We've already written the golden model in `golden_model/golden_model.py`. Run

```bash
cd golden_model
python golden_model.py --data path/to/data
```

The final result is in `out/golden_model_result.out`.

## 2. Simulation Results
We've written small unit testbenches for all the submodules in our design. They can all be run using verilator, which should all pass.

First, we need to generate the memory hex files for input, so run
```bash
cd scripts
python prepare_weight_mem.py
```

To run the final testbench, you need to have `icarus-iverilog`. As `icarus-iverilog` is event-driven, it will be slower (expected a few minutes to run)

```bash
iverilog -g2005 -o tb_dpu.vvp tb/tb_dpu.v src/*.v io/dpu_io_adapter.v
vvp tb_dpu.vvp
```

The final result is in `out/tb_result.out`.

## 3. Architecture Introduction
Your architecture introduction with detailed figures and descriptions. And you also need to describe what’s your parallel strategy (dataflow, data mapping, etc.)
TBD

## 4. Module Design Hierarchy
Show your module design hierarchy.
TBD

## 5. Model Run Report
An STA report to claim your frequency is no less than 100MHz;
Power report, resources utilization report (find them in the VIVADO tool) of the implementation version.
Provide the end-to-end runtime of the whole model (or the scope of model you implemented).
TBD

## 6. Interface Design
Claim the interface of your DPU design on the PL side.
TBD

## 7. System Framework & Video Demo
Introduce your system framework and submit a video if you have successfully run your design on board.
TBD