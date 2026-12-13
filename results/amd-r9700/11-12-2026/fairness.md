# Fairness between servers sharing one GPU

Data: `results/amd-r9700/11-12-2026`. Made by `fairness.py`.

Jain's index: 1 = all servers get the same, 1/N = one server gets everything.

Measured on work: requests/s of each server while all N were busy. Pair = most work / least work.

## Least fair

| Environment | N | Worst pair | Ratio | Values | Jain |
|---|---|---|---|---|---|
| passthrough | 5 | process 4 / process 3 | **1.06x** | 0.28 vs 0.26 requests/s | 0.999 |
| passthrough | 3 | process 3 / process 1 | **1.05x** | 0.63 vs 0.60 requests/s | 1.000 |
| passthrough | 7 | process 4 / process 7 | **1.05x** | 0.20 vs 0.19 requests/s | 1.000 |
| container | 5 | container 2 / container 5 | **1.06x** | 0.33 vs 0.31 requests/s | 0.999 |
| container | 7 | container 4 / container 7 | **1.04x** | 0.23 vs 0.22 requests/s | 1.000 |
| container | 3 | container 2 / container 3 | **1.03x** | 0.70 vs 0.68 requests/s | 1.000 |
| vgpu-proxy | 3 | VM 1 / VM 3 | **3.54x** | 1.27 vs 0.36 requests/s | 0.706 |
| vgpu-proxy | 2 | VM 1 / VM 2 | **1.15x** | 1.24 vs 1.08 requests/s | 0.995 |
| vgpu-proxy | 7 | VM 2 / VM 7 | **1.13x** | 0.22 vs 0.19 requests/s | 0.998 |

## Every N

| Environment | N | Jain | Worst pair | All busy together |
|---|---|---|---|---|
| passthrough | 2 | 1.000 | process 2 / process 1 = 1.00x | 145 s (100%) |
| passthrough | 3 | 1.000 | process 3 / process 1 = 1.05x | 77 s (96%) |
| passthrough | 4 | 1.000 | process 2 / process 4 = 1.01x | 141 s (99%) |
| passthrough | 5 | 0.999 | process 4 / process 3 = 1.06x | 174 s (95%) |
| passthrough | 6 | 1.000 | process 4 / process 1 = 1.01x | 218 s (99%) |
| passthrough | 7 | 1.000 | process 4 / process 7 = 1.05x | 247 s (96%) |
| passthrough | 8 | 1.000 | process 1 / process 2 = 1.01x | 291 s (99%) |
| container | 2 | 1.000 | container 2 / container 1 = 1.00x | 122 s (100%) |
| container | 3 | 1.000 | container 2 / container 3 = 1.03x | 69 s (93%) |
| container | 4 | 1.000 | container 3 / container 2 = 1.01x | 123 s (99%) |
| container | 5 | 0.999 | container 2 / container 5 = 1.06x | 148 s (95%) |
| container | 6 | 1.000 | container 4 / container 5 = 1.02x | 185 s (98%) |
| container | 7 | 1.000 | container 4 / container 7 = 1.04x | 212 s (96%) |
| container | 8 | 1.000 | container 2 / container 6 = 1.01x | 249 s (98%) |
| vgpu-proxy | 2 | 0.995 | VM 1 / VM 2 = 1.15x | 39 s (90%) |
| vgpu-proxy | 3 | 0.706 | VM 1 / VM 3 = 3.54x | 28 s (21%) |
| vgpu-proxy | 4 | 1.000 | VM 3 / VM 4 = 1.04x | 125 s (96%) |
| vgpu-proxy | 5 | 0.999 | VM 4 / VM 1 = 1.09x | 157 s (92%) |
| vgpu-proxy | 6 | 0.999 | VM 2 / VM 3 = 1.09x | 193 s (93%) |
| vgpu-proxy | 7 | 0.998 | VM 2 / VM 7 = 1.13x | 219 s (90%) |
| vgpu-proxy | 8 | 1.000 | VM 7 / VM 1 = 1.05x | 260 s (95%) |
