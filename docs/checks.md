# Verification

Run `mix test --warnings-as-errors`, `bash test/space.sh` and the two-shell smoke check in the README. The socket suite uses real loopback TCP on port 14141 with manually controlled server clocks. The Python peer uses a real clock. Each must exit zero. The benchmark is independent.

## Evidence from Linux loopback

- The 72 ExUnit cases include checks for long heartbeat intervals, accelerated clocks and checkpoint-gated delivery, explicit field authority, idempotent refill requests, mounted child checkpoints, reparenting, pose exclusion, exact welcome line limits and persistent 4× and paused clocks. One case checks 800 generated packets over 20 sessions against a position oracle. Another suspends the connection process and verifies eviction and recovery to revision 270. Test ordering varies with the seed. The generated trace uses its own fixed random seed.
- `mix test --only regroup` covers [#13](https://github.com/plattegruber/actor-sync/issues/13). Two independent bodies with one mounted tank join after release and split before a restart. The checks cover both busy directions, distinct motion, preserved fields, rejected old samples, disconnected lease expiry, adapter defaults and overlapping snapshots with an unrelated grant still active. For an engine check, release both bodies, regroup, request physics on both, then release and split. Verify two grants → one → two and the same three bound IDs throughout.
- `mix test --only teardown` covers [#19](https://github.com/plattegruber/actor-sync/issues/19). Closing both TCP endpoints while the connection task awaits a final event reproduced the reported OTP 27 `:einval` failure on Linux. The test requires a normal task exit, an early busy response, recovery from the last accepted checkpoint at lease expiry, rejection of the previous token and a single event effect after retry. A second test closes four successive sessions with eight independent groups sending motion and delegated field updates.
- `mix test test/entity_test.exs` covers [#18](https://github.com/plattegruber/actor-sync/issues/18), including eight concurrent creates, a single-ID read with an unrelated body that cannot be advanced, renamed fields, same-version writer mismatches, explicit migrations and atomic patches. The captured UE 5.9 export matches all five fields. Reversing the grapple writer fails preflight. `python3 test/entity_tcp.py` checks offline edits, a cold host restart, the restored grant and rejection of the old token.
- `mix test --only upgrade` exercises migration failure on the second child, dry runs, conversion steps, two restarts with durable event deduplication and v1 and v2 TCP clients against one migrated store. `mix test test/preflight_test.exs` checks the 48-tank report alongside two client errors, semantic review, local renames, old-client rules and read-only Mix task behavior.
- The engine runner now requires a reflected class export and a successful offline schema check before launching games. It also checks a temporary local gauge edit, ignores delegated and unrelated properties and expects one warning per binding in the first two games. Those two additions await an Unreal build.
- `python3 test/tank.py` exercised accepted valve changes and immediate host takeover on a confirmed disconnect. The replacement TCP peer received 45 L and a closed valve. A previous token was rejected. Killing the Elixir VM just before committing the disconnected edit restored all three prior values (60 L, requested open, actually open). Killing it just after commit restored all three edited values (45 L, requested closed, actually closed). The two-child TCP case checks independent fields, atomic rejection of a missing sibling and a mixed host write, and rejection of an old grant at sequence 777. The suite also restored the host on the same port after an isolated edit and accepted a new valve sample. In both crash cases the new grant matched the restored snapshot and rejected the old token. See the Windows report below for the earlier Unreal tank probe.
- `python3 test/faults.py` passed on disposable local processes. Killing the Python writer led to one moving ship and stale-token rejection. Killing the BEAM VM immediately before saving an event left a pending report on replay. Killing it immediately after replacement but before acknowledgement yielded one delivery even after retransmission under a second event ID. These are process failures with the filesystem intact. No power loss was simulated.
- `python3 test/latency.py` delivered two ordered replies in 1.122 seconds and accepted a mounted checkpoint through the delayed relay. See the Win64 report for the matching game test.
- `bash test/space.sh` passed with g++ against the exact plugin headers for coordinates, lease cutoff and revision tracking. It checks overlapping pings at 1,120 ms RTT, expired and prior-session responses, missing items, duplicates, a dropped revision, resync, 1,000 staged rows and the exact JSON integer boundary.
- `python3 test/test_engine_driver.py` covers project generation, missing engines, report parsing, rejection of stale observations after host restart and rejection of a 12.89 m/s flight reporting 10 m/s. Unreal code did not run during these checks.

- `python3 test/capacity.py` exercised 60 independent groups with a disposable in-memory adapter. The 100 ms run retained 40 grants, returning capacity for 20. At 200 ms all 60 remained granted. A third run adds 21 groups to a running set of 39 and checks the progress of all original grants and the deferred bodies. The ExUnit test releases a slot, admits a replacement and confirms a stalled group still expires.

## Windows test report

[Issue #5](https://github.com/plattegruber/actor-sync/issues/5) records the Win64 UE 5.9.0 compiler findings. [Issue #6](https://github.com/plattegruber/actor-sync/issues/6) reports that both patches together passed Unreal Automation and all three standalone sessions, including recovery and group visibility retry. Measured flight speed was 10.017 m/s at the test cap. The uncapped NullRHI run on that machine measured 12.886 m/s. Rendered and packaged games need their own timing checks.

[The UE 5.9 report on 59df9eb](https://github.com/plattegruber/actor-sync/issues/7#issuecomment-8208300507) confirmed 80 L closed → 60 L open → 45 L closed, one tank, the untouched local field, 10.033 m/s and tow re-entry. Testers also kept a game alive across a host crash and verified that a mismatched type or writer blocked only the tank. This preceded the vessel migration, refill and new command API. This run covered Development Editor games.

[Testers verified 9f48754](https://github.com/plattegruber/actor-sync/issues/7#issuecomment-8209760571) on Win64 UE 5.9.0. The vessel moved at 10.020 m/s. Capture, the approved refill, both restart directions and tow re-entry passed. They also verified the writer diagnostic and refill retries across crashes before and after commit. The two mounted sessions were added after this test.

[Win64 testers confirmed da40a91](https://github.com/plattegruber/actor-sync/issues/8#issuecomment-8210023400) passed all five games on UE 5.9.0. The game maintained the child's 200 cm offset within 0.5 cm through both motion modes and restored 45 L closed. Their separate two-child experiment also passed across an Elixir restart. Game six brings that experiment into the repo.

[Testers verified all six games on 7f4d9fb](https://github.com/plattegruber/actor-sync/issues/8#issuecomment-8210310011), including one body, three IDs and zero rejections. Their separate packaged Win64 Development run on da40a91 passed all five scenarios at 10.020 m/s with NullRHI. The additional endurance test survived 12 host and four game kills in 440 seconds. Rendering, Shipping and Blueprint-only builds remain unverified.

[All seven games passed on 9b37683](https://github.com/plattegruber/actor-sync/issues/9#issuecomment-8210501541). An independent stepped-delay flight saw all 20 pongs at 1,120 ms RTT in one continuous session. Suppressing every pong caused takeover in 3.747 seconds. [The Windows registry check](https://github.com/plattegruber/actor-sync/issues/10#issuecomment-8210431761) also confirmed rejection of the oversized catalog before modifying the store. [All nine games passed together on 7ef72be](https://github.com/plattegruber/actor-sync/issues/12#issuecomment-8210822919), with 40 owners at 100 ms and 60 at 200 ms. Testers also verified live additions in a packaged Development game. The new tenth game adds that scenario to the runner and awaits a combined run.

[The prototype in #18](https://github.com/plattegruber/actor-sync/issues/18) was tested by its author on UE 5.9 Win64 Development Editor and a staged Development executable with NullRHI. They measured 9.983 and 9.982 m/s respectively, with a mounted winch and a single grant across two launches per binary. [The team subsequently verified 3355dc9](https://github.com/plattegruber/actor-sync/issues/18#issuecomment-8226434674) with a matching fresh export and 9.982 m/s in both binaries. A separate packaged run kept the game alive across three forced host restarts with offline edits, four distinct sessions and zero observed rejections. These results predate the listener teardown fix.

## Engine checks still to run

Start with [the disposable local runner](../LOCAL-UNREAL.md). The following command is an alternative for running just the fixture on an existing project.

After building the project described in the quickstart, supply absolute paths and run the fixture check. Inspect the automation report for one executed passing test named ActorSync.Protocol.V1. An empty result is a failure.

```sh
"$UE/Engine/Binaries/Linux/UnrealEditor-Cmd" "$PROJECT" -unattended -NullRHI -nosound \
  -ActorSyncFixture="$PWD/fixtures/v1.json" \
  -ExecCmds="Automation RunTests ActorSync.Protocol.V1" \
  -TestExit="Automation Test Queue Empty" -ReportExportPath="$PWD/ue-report"
```

The following matrix separates observed service behavior from checks requiring real peers. Use a separate demo store per case. In IEx inspect ActorSync.status(Demo.World), Demo.load("demo.state"), and the component flags. Fail each case if any listed invariant fails.

| Case | Automated evidence here | Remaining real-peer check |
|---|---|---|
| T01 | Two Registry processes successively update one stable ID. Smoke reconnects. | Start PIE before and after Elixir. Restart the publishing process. Count one bound hull. |
| T02 | Revisioned delete prevents ID reuse. Interest removal and re-entry preserve identity. | Use placed_only, stream the level out and in, register a duplicate and check both paths in the warning. Release, delete and verify no resurrection. |
| T03 | Command receipt and result, mission update and retry after lost event acknowledgement produce one damage record. | Trigger Cable Snapped, interrupt the return path, restart sender and check the pending file clears once with one damage record. |
| T04 | Mutations queued during a snapshot, early grant refusal and explicit refresh return the correct set. | Drop one put via a local testing relay, send the next revision and require a new baseline before grant. |
| T05 | Retried release advances 600 m in 60 simulated seconds within 1 cm. | Call Release Physics, wait for acknowledgement, close for 60 s and measure X using actual elapsed time. |
| T06 | Two-member group, partition, lost first grant, restart and stale tokens. | Terminate the game during a tow and check both bodies transfer together. The demo has no tether physics. |
| T07 | Moving-origin arithmetic, rotation validation, portable C++ coordinate round trip and invalid origin rejection. | Switch cameras and shift world origin. Compare absolute X within 1 cm and quaternion orientation within 10⁻⁵ radians. Session and token must remain unchanged. |
| T08 | Grounded position remains fixed and accelerated clock cannot receive grants. | Ground the ship in the host after release, reconnect and verify no physics flag while simulation time advances. |
| T09 | Invalid key, world, version, quaternion and unauthorized write are rejected. | Check game logs and UI for redacted diagnostics and unchanged state. |
| T10 | Competing socket refused, blocked lease expires and previously accepted motion survives. | Connect a second game and block the first past expiry. Restore both. Check a single owner and bounded queues in the overlay. |

The editor automation test covers fixture decoding, units, rotation, the lease cutoff and valid and invalid binding declarations. The local runner checks vessel commands and recovery alongside tank refill and reconnection. The mounted runner additionally checks offset preservation in both motion modes and after re-entry. Remaining two-runtime checks are manual. No Unreal run or game-thread timing was possible on the onboarding machine.

## Release decision

Keep the prototype out of production until both peers pass the matrix on each supported engine and platform. Record build IDs, seeds, engine version, logs, storage configuration and observed timing. Repeat with realistic latency, frame stalls longer than the lease, lost acknowledgements and a slow or full disk. Test actual TLS termination, credential rotation and the production host transaction boundary. Verify that corrupt storage fails closed and that restoration preserves deduplication history. Check packaging, large-world physics, queue peaks, memory growth and frame timings over sustained production-scale runs. A passing synthetic benchmark alone cannot establish any of these properties.
