# Fairness between servers sharing one GPU

Data: `results/amd-r9700/12-12-2026`. Made by `fairness.py`.

Jain's index: 1 = all servers get the same, 1/N = one server gets everything.

Measured on work: requests/s of each server while all N were busy. Pair = most work / least work.

## Least fair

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

## Every N

| Environment | N | Jain | Worst pair | All busy together |
|---|---|---|---|---|
| passthrough | 2 | 1.000 | process 1 / process 2 = 1.00x | 41 s (100%) |
| passthrough | 3 | 0.999 | process 1 / process 2 = 1.06x | 80 s (96%) |
| passthrough | 4 | 1.000 | process 4 / process 2 = 1.01x | 141 s (99%) |
| passthrough | 5 | 0.999 | process 4 / process 3 = 1.07x | 175 s (96%) |
| passthrough | 6 | 1.000 | process 5 / process 2 = 1.01x | 218 s (99%) |
| passthrough | 7 | 1.000 | process 6 / process 7 = 1.05x | 248 s (97%) |
| passthrough | 8 | 1.000 | process 8 / process 1 = 1.01x | 290 s (99%) |
| container | 2 | 1.000 | container 1 / container 2 = 1.00x | 123 s (100%) |
| container | 3 | 0.999 | container 2 / container 3 = 1.08x | 68 s (93%) |
| container | 4 | 1.000 | container 1 / container 2 = 1.01x | 120 s (99%) |
| container | 5 | 0.999 | container 2 / container 3 = 1.07x | 149 s (96%) |
| container | 6 | 1.000 | container 4 / container 6 = 1.01x | 187 s (99%) |
| container | 7 | 1.000 | container 4 / container 3 = 1.04x | 213 s (97%) |
| container | 8 | 1.000 | container 5 / container 7 = 1.01x | 249 s (99%) |
| vgpu-proxy | 2 | 1.000 | VM 1 / VM 2 = 1.01x | 40 s (99%) |
| vgpu-proxy | 3 | 0.710 | VM 3 / VM 2 = 3.49x | 38 s (31%) |
| vgpu-proxy | 4 | 0.998 | VM 2 / VM 3 = 1.09x | 119 s (96%) |
| vgpu-proxy | 5 | 0.997 | VM 4 / VM 2 = 1.15x | 153 s (93%) |
| vgpu-proxy | 6 | 0.998 | VM 1 / VM 3 = 1.13x | 195 s (95%) |
| vgpu-proxy | 7 | 1.000 | VM 3 / VM 6 = 1.04x | 230 s (97%) |
| vgpu-proxy | 8 | 1.000 | VM 8 / VM 6 = 1.06x | 259 s (96%) |
