# Verify on your own Unreal installation

Use a local machine with the Unreal Editor and the C++ toolchain required by that installed engine version. The test also needs Python 3.10 or newer and Elixir 1.18 with Erlang/OTP 27 on PATH. No third-party Python or Mix packages are needed. The reported Win64 run used UE 5.9.0. The original UE 5.5 target still needs validation.

Use a recent checkout of main or extract its ZIP into a short local path. Open a terminal in the folder containing mix.exs. Close any running instances of this test project. You can leave your own game projects untouched. Do not run the cloud demo for this check. The runner starts its own local service.

## Windows PowerShell

Replace the example engine location with the folder containing the Engine subdirectory. Install the Visual Studio C++ game development workload and Windows SDK required by your Unreal installation first.

```powershell
mix --version
py -3 --version
py -3 test/engine.py "C:\Program Files\Epic Games\UE_5.9"
```

## Linux or macOS

Use the actual installation directory on your machine.

```sh
mix --version
python3 --version
python3 test/engine.py "/path/to/Unreal"
```

## What the runner does

It prints the path to a new temporary test folder, copies the plugin and a minimal C++ project there, and builds the Development Editor target. Before launching a game, the ActorSyncExport commandlet writes bindings.json and the runner checks it against the demo type registrations. It runs the shared fixture through Unreal Automation and requires a report containing exactly one successful ActorSync.Protocol.V1 test. The first build and shader initialization may take time.

It then launches a headless standalone game on the engine's Entry map. Only the standalone test games receive a 60 FPS cap. The runner compares X displacement with elapsed checkpoint time over at least three seconds, requiring 10 ± 0.5 m/s. The first and cruise records in result.json preserve that comparison.

A game module counts vessel Actors, observes their movement, and requests a single cargo delivery. The runner checks host checkpoints and the shipment ledger, changes the mission from Elixir, and waits for the Actor to observe the change. **It force-terminates the disposable game and Elixir test processes it starts.** The service must resume from the checkpoint within 1 cm of the constant-velocity reference. A fresh game session must see a moving owner with the changed mission and only one delivery. A third game starts with a hidden tow partner. After the initial refusal, the host reveals the partner. The same session must acquire both ships and send checkpoints without a manual resume. The test leaves its temporary project and logs on disk.

The tank runs alongside the vessel. It starts at 80 L with a closed valve. The runner requires the vessel to handle the capture command and return `target_set`. After a physical checkpoint Elixir consumes 5 L. At 75 L the test actuator requests a 10 L refill. Elixir must approve it exactly once and the gauge must reach 85 L. The host changes the gauge to 60 L and requests opening. The probe opens the valve and the server must see the accepted state. Immediately after the socket closes, the host changes fuel to 45 L and closes the valve. The next two sessions must observe one tank with those host values despite an open local default. The same-named unbound property must remain at -1. The Win64 report on 9f48754 covers the standalone tank and migrated vessel.

During the second game the runner opens the valve, kills the Elixir host and uses a separate port to commit 45 L and a closed valve to the same store. It restarts the host on the original port with Unreal still running. The game must bind to a new session, show the offline edit, preserve a single delivery and reopen the valve under its fresh grant. Check `rebound` and `reopened` in result.json. The runner ignores earlier gauge observations when checking the new session.

Games four and five run the same build with `-ProbeMounted` and an isolated host store. The game attaches a child with ID `tank-1` at +200 cm Z. The probe checks that offset within 0.5 cm during host motion and delegated physics. Only `ship` supplies a body. The child must receive the host edit and report the open valve under the shared grant. After forced exit and an offline edit the next game must recover one tank at 45 L closed, then report a fresh opening. See the `mounted` section in result.json.

Game six adds `-ProbeSiblings`. It keeps the game running across an Elixir restart with two child IDs and one body. The game positions the second child 300 cm to the side of the first. Each `PROBE_PAIR` log entry reports both gauges and valve states from the same tick in ID order. Expect 80 L closed and 12 L closed, then 60 L open and 12 L closed. Offline edits set 45 L closed and 15 L open. Reopening the first valve must leave the second at 15 L open. The `siblings` section of result.json records each transition.

Game seven routes a mounted flight through an ordered loopback relay with 560 ms delay in each direction. The 1,120 ms round trip exceeds the 1,000 ms heartbeat. The same session must retain ownership for 20 seconds, advance by at least 120 checkpoints and propagate the valve change. The relay permits only one connection. See `delayed` in result.json.

Games eight and nine use the same 60 independent bodies with a temporary in-memory store. With 100 ms updates expect 40 physics owners and 20 deferred groups. At 200 ms expect all 60 owners. Over 14 seconds every granted group must advance without reconnecting. The runner requires matching host and game counts and records both cases under `fleet`.

Game ten starts with 39 grants at 100 ms and adds 21 groups while Unreal is running. It verifies the original grants keep their tokens and advance, one new group joins them, and all 20 deferred bodies travel more than 150 m under Elixir over 16 seconds. Admission can encounter a stale baseline while the burst arrives. Repeated refusals after admission fail the check. See `growing` in result.json.

Success requires an exit code of zero, the final PASS line and a new result.json inside that run's printed folder. A missing prerequisite, build error, missing report, timeout or interrupted process provides no pass. Keep the first error, the engine version from Engine/Build/Build.version, automation/index.json, flight-1.log through flight-10.log and result.json as available. Review logs for private paths or identifiers before sharing. The generated folder may be removed after preserving the evidence.

This run does not cover every scenario. It uses NullRHI and local TCP. Complete the remaining real-peer rows in [the verification matrix](docs/checks.md), including rendering, PIE, streaming, a real tow, partitions and frame stalls. Never use the public demo credential for a production deployment.

## Upgrade and diagnostic checks

The runner saves the commandlet's class metadata in `bindings.json`. Games one and two use `-ProbeDrift`. The probe temporarily sets the local gauge to 75 L, checks twice for a single mismatch and restores the test edits before the next checkpoint. Editing the local-only property and the delegated valve must produce zero mismatches. The harness requires one field-specific warning for each binding, plus a fresh check after the live host restart. Look for `PROBE_DRIFT_OK` at 80 L in flight-1.log and twice at 45 L in flight-2.log. See [the upgrade guide](docs/upgrades.md) for the standalone commandlet and Blueprint API.

## Typed Dredger and winch

Run the typed example separately from the ten-game suite. Without an engine, run `mix test test/entity_test.exs`, `mix actor_sync.check examples/entity_preflight.exs --json` and `python3 test/entity_tcp.py`. The preflight uses the [captured UE 5.9 export](fixtures/entity-ue59.json) unless you set `ACTOR_SYNC_EXPORT` to another JSON path.

With Unreal installed, run the following from the repo root. On Windows use `py -3` in place of `python3`.

```sh
python3 test/entity_game.py "/path/to/Unreal"
```

The runner builds a disposable Probe and prints its evidence directory. It exports the two classes with `-ProbeEntities`, checks the fresh bindings against the typed declarations, then launches two NullRHI game processes with a host restart between them. It stops the disposable game processes forcibly to test disconnect recovery. The moving Dredger and mounted winch share one grant. The test checks the requested and observed grapple positions, 8 m of line, 10 ± 0.5 m/s motion, the local light and clean bindings. After offline edits, the second launch must see target `comet-19`, a closed grapple and 2 m of line.

To reuse the resulting editor build, append `--project "/path/to/evidence"` with the directory containing `Probe/`. For a staged Win64 Development build from that same project, also append `--packaged`. The runner expects `Probe/Saved/StagedBuilds/Windows/Probe/Binaries/Win64/Probe.exe`. The packaged run uses the staged settings and skips the editor-only export.
