# Fairness between servers sharing one GPU

Data: `results/amd-r9700/11-12-2026`. Made by `fairness.py`.

Jain's index: 1 = all servers get the same, 1/N = one server gets everything.

- **Work**: requests/s of each server while all N were busy. Pair = most work / least work.
- **TTFT**: 1 / mean TTFT of each server. Pair = slowest / fastest.

## Least fair: work done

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

## Least fair: time to first token

| Environment | N | Worst pair | Ratio | Values | Jain |
|---|---|---|---|---|---|
| passthrough | 3 | process 3 / process 2 | **1.51x** | 98 vs 65 ms | 0.961 |
| passthrough | 5 | process 3 / process 4 | **1.41x** | 248 vs 176 ms | 0.976 |
| passthrough | 7 | process 7 / process 6 | **1.33x** | 403 vs 302 ms | 0.987 |
| container | 5 | container 5 / container 2 | **1.46x** | 188 vs 128 ms | 0.969 |
| container | 3 | container 1 / container 2 | **1.40x** | 80 vs 57 ms | 0.974 |
| container | 7 | container 1 / container 4 | **1.36x** | 332 vs 244 ms | 0.983 |
| vgpu-proxy | 3 | VM 3 / VM 1 | **1.84x** | 85 vs 46 ms | 0.915 |
| vgpu-proxy | 5 | VM 1 / VM 4 | **1.42x** | 165 vs 117 ms | 0.978 |
| vgpu-proxy | 7 | VM 7 / VM 5 | **1.32x** | 293 vs 222 ms | 0.989 |

## Every N

| Environment | N | Jain (work) | Worst pair (work) | Jain (TTFT) | Worst pair (TTFT) | All busy together |
|---|---|---|---|---|---|---|
| passthrough | 2 | 1.000 | process 2 / process 1 = 1.00x | 1.000 | process 2 / process 1 = 1.01x | 145 s (100%) |
| passthrough | 3 | 1.000 | process 3 / process 1 = 1.05x | 0.961 | process 3 / process 2 = 1.51x | 77 s (96%) |
| passthrough | 4 | 1.000 | process 2 / process 4 = 1.01x | 0.999 | process 4 / process 3 = 1.08x | 141 s (99%) |
| passthrough | 5 | 0.999 | process 4 / process 3 = 1.06x | 0.976 | process 3 / process 4 = 1.41x | 174 s (95%) |
| passthrough | 6 | 1.000 | process 4 / process 1 = 1.01x | 1.000 | process 2 / process 3 = 1.06x | 218 s (99%) |
| passthrough | 7 | 1.000 | process 4 / process 7 = 1.05x | 0.987 | process 7 / process 6 = 1.33x | 247 s (96%) |
| passthrough | 8 | 1.000 | process 1 / process 2 = 1.01x | 0.999 | process 4 / process 5 = 1.09x | 291 s (99%) |
| container | 2 | 1.000 | container 2 / container 1 = 1.00x | 0.997 | container 1 / container 2 = 1.12x | 122 s (100%) |
| container | 3 | 1.000 | container 2 / container 3 = 1.03x | 0.974 | container 1 / container 2 = 1.40x | 69 s (93%) |
| container | 4 | 1.000 | container 3 / container 2 = 1.01x | 1.000 | container 2 / container 3 = 1.02x | 123 s (99%) |
| container | 5 | 0.999 | container 2 / container 5 = 1.06x | 0.969 | container 5 / container 2 = 1.46x | 148 s (95%) |
| container | 6 | 1.000 | container 4 / container 5 = 1.02x | 0.994 | container 5 / container 4 = 1.23x | 185 s (98%) |
| container | 7 | 1.000 | container 4 / container 7 = 1.04x | 0.983 | container 1 / container 4 = 1.36x | 212 s (96%) |
| container | 8 | 1.000 | container 2 / container 6 = 1.01x | 1.000 | container 6 / container 1 = 1.07x | 249 s (98%) |
| vgpu-proxy | 2 | 0.995 | VM 1 / VM 2 = 1.15x | 0.998 | VM 2 / VM 1 = 1.10x | 39 s (90%) |
| vgpu-proxy | 3 | 0.706 | VM 1 / VM 3 = 3.54x | 0.915 | VM 3 / VM 1 = 1.84x | 28 s (21%) |
| vgpu-proxy | 4 | 1.000 | VM 3 / VM 4 = 1.04x | 0.992 | VM 1 / VM 3 = 1.28x | 125 s (96%) |
| vgpu-proxy | 5 | 0.999 | VM 4 / VM 1 = 1.09x | 0.978 | VM 1 / VM 4 = 1.42x | 157 s (92%) |
| vgpu-proxy | 6 | 0.999 | VM 2 / VM 3 = 1.09x | 0.997 | VM 5 / VM 4 = 1.19x | 193 s (93%) |
| vgpu-proxy | 7 | 0.998 | VM 2 / VM 7 = 1.13x | 0.989 | VM 7 / VM 5 = 1.32x | 219 s (90%) |
| vgpu-proxy | 8 | 1.000 | VM 7 / VM 1 = 1.05x | 0.997 | VM 1 / VM 7 = 1.21x | 260 s (95%) |
