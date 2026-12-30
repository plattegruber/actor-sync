# Loopback measurements

Two simultaneous 600-second trials on a Debian 13 x86-64 cloud instance, Intel Xeon Platinum 8573C, five BEAM schedulers per VM, 32 GiB cgroup memory limit. Elixir 1.18.3 / OTP 27. Each trial runs its own service and synthetic TCP peer in one VM. The host uses in-memory state and no disk writes. Tests and other development work shared the machine. The trials began before the last listener startup and subscription refinements. A separate short run checked the updated code.

```sh
mix run examples/bench.exs 100 600 &
small=$!
mix run examples/bench.exs 1000 600
wait "$small"
```

Use multiples of 100. Default ports are 15000 plus body count. Override with BENCH_PORT. Each group contains 100 bodies, with a full group sent every 100 ms for 6,000 ticks. Missing sample notifications fail the run. Age is wall time from generating the batch to service validation, including local encode and queue time. Queue depth samples the world mailbox after each tick, so transient peaks can be missed. Memory includes the synthetic peer. First snapshot measures connection through sending ready. Bandwidth counts TCP application bytes in both directions including setup, excluding IP, TCP and TLS overhead. The recovery check closes the connection without release and compares body 1 with its constant velocity trajectory after 5.2 s.

| Bodies | Elapsed | Traffic MB/s | Peak VM MiB | Max sampled queue | Age p50 / p95 | First snapshot | Recovery error |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 100 | 600.005 s | 0.135 | 48.8 | 1 | 1 / 5 ms | 32 ms | < 10⁻¹¹ m |
| 1,000 | 600.010 s | 1.336 | 57.5 | 1 | 7 / 16 ms | 71 ms | < 10⁻¹¹ m |

The 100-body peer sent 81,079,109 bytes and received 134,652. The 1,000-body peer sent 801,089,894 and received 592,713. The updated three-second 1,000-body run completed 30 ticks with 8 / 22 ms sample ages at p50 / p95 and less than 1 cm error.

At 10 Hz, a 10 m/s vessel moves 1 m between samples. A five-second lease permits 50 m of travel before fallback if the last renewal coincides with the last checkpoint. Exact constant-velocity extrapolation explains the very small error here. Acceleration, collisions and delayed packets can produce much larger errors. Sending twice as often would roughly double the motion payload. These defaults remain provisional. This test did not measure game-thread cost, synchronized rendering, disk durability overhead, Internet latency, or Unreal capacity.

A separate 30-second regression check after adding revision-gated acquisition and per-group checkpoint deadlines processed 1,000 synthetic bodies at 10 Hz. It measured 6 ms median and 14 ms p95 sample age, 54 ms for the snapshot and a maximum sampled mailbox depth of 1. Recovery error for the reference body was 0 m in that trial. The original ten-minute numbers above predate the hardening changes.
