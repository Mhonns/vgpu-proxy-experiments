# Fairness between servers sharing one GPU

Data: `results/amd-r9700/12-12-2026`. Made by `fairness.py`.

Jain's index: 1 = all servers get the same, 1/N = one server gets everything.

- **Work**: requests/s of each server while all N were busy. Pair = most work / least work.
- **TTFT**: 1 / mean TTFT of each server. Pair = slowest / fastest.

## Least fair: work done

| Environment | N | Worst pair | Ratio | Values | Jain |
|---|---|---|---|---|---|
| passthrough | 5 | process 4 / process 3 | **1.07x** | 0.28 vs 0.26 requests/s | 0.999 |
| passthrough | 3 | process 1 / process 2 | **1.06x** | 0.61 vs 0.58 requests/s | 0.999 |
| passthrough | 7 | process 6 / process 7 | **1.05x** | 0.20 vs 0.19 requests/s | 1.000 |
| container | 3 | container 2 / container 3 | **1.08x** | 0.72 vs 0.66 requests/s | 0.999 |
| container | 5 | container 2 / container 3 | **1.07x** | 0.33 vs 0.31 requests/s | 0.999 |
| container | 7 | container 4 / container 3 | **1.04x** | 0.23 vs 0.22 requests/s | 1.000 |
| vgpu-proxy | 3 | VM 3 / VM 2 | **3.49x** | 1.29 vs 0.37 requests/s | 0.710 |
| vgpu-proxy | 5 | VM 4 / VM 2 | **1.15x** | 0.32 vs 0.28 requests/s | 0.997 |
| vgpu-proxy | 6 | VM 1 / VM 3 | **1.13x** | 0.25 vs 0.22 requests/s | 0.998 |

## Least fair: time to first token

| Environment | N | Worst pair | Ratio | Values | Jain |
|---|---|---|---|---|---|
| passthrough | 3 | process 3 / process 2 | **1.57x** | 104 vs 66 ms | 0.958 |
| passthrough | 5 | process 3 / process 2 | **1.40x** | 244 vs 175 ms | 0.977 |
| passthrough | 7 | process 7 / process 6 | **1.24x** | 397 vs 319 ms | 0.993 |
| container | 5 | container 3 / container 2 | **1.55x** | 192 vs 124 ms | 0.964 |
| container | 3 | container 1 / container 2 | **1.45x** | 83 vs 57 ms | 0.972 |
| container | 7 | container 3 / container 6 | **1.24x** | 292 vs 235 ms | 0.993 |
| vgpu-proxy | 5 | VM 1 / VM 4 | **1.52x** | 175 vs 115 ms | 0.974 |
| vgpu-proxy | 3 | VM 1 / VM 3 | **1.40x** | 86 vs 62 ms | 0.979 |
| vgpu-proxy | 7 | VM 1 / VM 4 | **1.28x** | 270 vs 212 ms | 0.991 |

## Every N

| Environment | N | Jain (work) | Worst pair (work) | Jain (TTFT) | Worst pair (TTFT) | All busy together |
|---|---|---|---|---|---|---|
| passthrough | 2 | 1.000 | process 1 / process 2 = 1.00x | 1.000 | process 2 / process 1 = 1.01x | 41 s (100%) |
| passthrough | 3 | 0.999 | process 1 / process 2 = 1.06x | 0.958 | process 3 / process 2 = 1.57x | 80 s (96%) |
| passthrough | 4 | 1.000 | process 4 / process 2 = 1.01x | 0.999 | process 2 / process 4 = 1.08x | 141 s (99%) |
| passthrough | 5 | 0.999 | process 4 / process 3 = 1.07x | 0.977 | process 3 / process 2 = 1.40x | 175 s (96%) |
| passthrough | 6 | 1.000 | process 5 / process 2 = 1.01x | 0.999 | process 6 / process 5 = 1.07x | 218 s (99%) |
| passthrough | 7 | 1.000 | process 6 / process 7 = 1.05x | 0.993 | process 7 / process 6 = 1.24x | 248 s (97%) |
| passthrough | 8 | 1.000 | process 8 / process 1 = 1.01x | 0.999 | process 4 / process 7 = 1.09x | 290 s (99%) |
| container | 2 | 1.000 | container 1 / container 2 = 1.00x | 0.999 | container 2 / container 1 = 1.07x | 123 s (100%) |
| container | 3 | 0.999 | container 2 / container 3 = 1.08x | 0.972 | container 1 / container 2 = 1.45x | 68 s (93%) |
| container | 4 | 1.000 | container 1 / container 2 = 1.01x | 0.999 | container 3 / container 4 = 1.06x | 120 s (99%) |
| container | 5 | 0.999 | container 2 / container 3 = 1.07x | 0.964 | container 3 / container 2 = 1.55x | 149 s (96%) |
| container | 6 | 1.000 | container 4 / container 6 = 1.01x | 0.999 | container 6 / container 5 = 1.11x | 187 s (99%) |
| container | 7 | 1.000 | container 4 / container 3 = 1.04x | 0.993 | container 3 / container 6 = 1.24x | 213 s (97%) |
| container | 8 | 1.000 | container 5 / container 7 = 1.01x | 0.999 | container 7 / container 4 = 1.11x | 249 s (99%) |
| vgpu-proxy | 2 | 1.000 | VM 1 / VM 2 = 1.01x | 0.999 | VM 2 / VM 1 = 1.08x | 40 s (99%) |
| vgpu-proxy | 3 | 0.710 | VM 3 / VM 2 = 3.49x | 0.979 | VM 1 / VM 3 = 1.40x | 38 s (31%) |
| vgpu-proxy | 4 | 0.998 | VM 2 / VM 3 = 1.09x | 0.999 | VM 1 / VM 3 = 1.07x | 119 s (96%) |
| vgpu-proxy | 5 | 0.997 | VM 4 / VM 2 = 1.15x | 0.974 | VM 1 / VM 4 = 1.52x | 153 s (93%) |
| vgpu-proxy | 6 | 0.998 | VM 1 / VM 3 = 1.13x | 0.994 | VM 3 / VM 1 = 1.25x | 195 s (95%) |
| vgpu-proxy | 7 | 1.000 | VM 3 / VM 6 = 1.04x | 0.991 | VM 1 / VM 4 = 1.28x | 230 s (97%) |
| vgpu-proxy | 8 | 1.000 | VM 8 / VM 6 = 1.06x | 0.998 | VM 2 / VM 8 = 1.17x | 259 s (96%) |
