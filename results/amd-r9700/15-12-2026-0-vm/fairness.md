# Fairness between servers sharing one GPU

Data: `results/amd-r9700/15-12-2026`. Made by `fairness.py`.

Jain's index: 1 = all servers get the same, 1/N = one server gets everything.

Measured on work: requests/s of each server while all N were busy. Pair = most work / least work.

## Least fair

| Environment | N | Worst pair | Ratio | Values | Jain |
|---|---|---|---|---|---|
| passthrough | 5 | process 2 / process 3 | **1.07x** | 0.28 vs 0.26 requests/s | 0.999 |
| passthrough | 7 | process 6 / process 1 | **1.04x** | 0.20 vs 0.19 requests/s | 1.000 |
| passthrough | 3 | process 1 / process 2 | **1.03x** | 0.62 vs 0.60 requests/s | 1.000 |
| container | 3 | container 2 / container 3 | **1.11x** | 0.73 vs 0.66 requests/s | 0.998 |
| container | 5 | container 2 / container 5 | **1.07x** | 0.33 vs 0.31 requests/s | 0.999 |
| container | 7 | container 2 / container 7 | **1.04x** | 0.23 vs 0.22 requests/s | 1.000 |
| vgpu-proxy | 3 | VM 1 / VM 2 | **2.34x** | 0.90 vs 0.39 requests/s | 0.844 |
| vgpu-proxy | 8 | VM 5 / VM 7 | **1.16x** | 0.19 vs 0.16 requests/s | 0.998 |
| vgpu-proxy | 5 | VM 5 / VM 4 | **1.15x** | 0.32 vs 0.28 requests/s | 0.998 |

## Every N

| Environment | N | Jain | Worst pair | All busy together |
|---|---|---|---|---|
| passthrough | 2 | 1.000 | process 1 / process 2 = 1.00x | 146 s (99%) |
| passthrough | 3 | 1.000 | process 1 / process 2 = 1.03x | 78 s (94%) |
| passthrough | 4 | 1.000 | process 3 / process 2 = 1.00x | 141 s (99%) |
| passthrough | 5 | 0.999 | process 2 / process 3 = 1.07x | 174 s (95%) |
| passthrough | 6 | 1.000 | process 1 / process 2 = 1.01x | 219 s (99%) |
| passthrough | 7 | 1.000 | process 6 / process 1 = 1.04x | 248 s (96%) |
| passthrough | 8 | 1.000 | process 5 / process 7 = 1.01x | 289 s (98%) |
| container | 2 | 1.000 | container 2 / container 1 = 1.00x | 36 s (100%) |
| container | 3 | 0.998 | container 2 / container 3 = 1.11x | 66 s (84%) |
| container | 4 | 1.000 | container 2 / container 3 = 1.01x | 123 s (99%) |
| container | 5 | 0.999 | container 2 / container 5 = 1.07x | 147 s (94%) |
| container | 6 | 1.000 | container 5 / container 6 = 1.01x | 187 s (99%) |
| container | 7 | 1.000 | container 2 / container 7 = 1.04x | 212 s (96%) |
| container | 8 | 1.000 | container 8 / container 6 = 1.01x | 249 s (99%) |
| vgpu-proxy | 2 | 1.000 | VM 2 / VM 1 = 1.00x | 40 s (100%) |
| vgpu-proxy | 3 | 0.844 | VM 1 / VM 2 = 2.34x | 47 s (37%) |
| vgpu-proxy | 4 | 0.998 | VM 2 / VM 3 = 1.11x | 117 s (94%) |
| vgpu-proxy | 5 | 0.998 | VM 5 / VM 4 = 1.15x | 150 s (88%) |
| vgpu-proxy | 6 | 0.999 | VM 2 / VM 3 = 1.07x | 192 s (93%) |
| vgpu-proxy | 7 | 1.000 | VM 7 / VM 3 = 1.04x | 226 s (94%) |
| vgpu-proxy | 8 | 0.998 | VM 5 / VM 7 = 1.16x | 257 s (94%) |
