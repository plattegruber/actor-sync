# Actor Sync 0.1

An Elixir authority service and an Unreal Engine plugin for persistent rigid bodies. The example follows one vessel named Kite, initially 100 m along +X, traveling at 10 m/s. No Loom installation, game project, database or Hex package is needed for the server.

**Prototype status** — Elixir 1.18.3 on OTP 27 was tested on Linux. Testers reported a successful Win64 UE 5.9.0 build and three headless sessions with the fixes for issues [#5](https://github.com/plattegruber/actor-sync/issues/5) and [#6](https://github.com/plattegruber/actor-sync/issues/6). UE 5.5 and rendered gameplay remain unverified. Use [the local Unreal runner](LOCAL-UNREAL.md) to build a disposable project and test your installed version. See [the test matrix](docs/checks.md), [protocol and design decision](docs/protocol.md) and [measurements](docs/benchmarks.md).

**Breaking API change for [#7](https://github.com/plattegruber/actor-sync/issues/7)** — [Migrate to explicit bindings](docs/bindings-proposal.md). The game owns the vessel and tank classes. Every synchronized field requires a writer. [Win64 UE 5.9 passed the standalone migration on 9f48754](https://github.com/plattegruber/actor-sync/issues/7#issuecomment-8209760571). Rebuild the game and plugin together.

[Mounted children](docs/bindings-proposal.md#mounted-tanks) have separate IDs and fields and share a parent's grant. Only the parent sends motion. The example game chooses the attachment and offset. [Win64 testers verified mounted recovery on da40a91](https://github.com/plattegruber/actor-sync/issues/8#issuecomment-8210023400). [The two-child runner passed on 7f4d9fb](https://github.com/plattegruber/actor-sync/issues/8#issuecomment-8210310011).

## Start the demo

In this cloud instance use the existing checkout and run the first two commands in each shell. On a local machine with Elixir 1.18 and OTP 27 installed, start in the repository root and skip those two commands.

```sh
cd /workspace/actor-sync
export PATH=/workspace/.actor-tools/bin:$PATH
mix compile --warnings-as-errors
mix test
bash test/space.sh
python3 test/test_engine_driver.py
python3 test/faults.py
python3 test/tank.py
python3 test/entity_tcp.py
mix actor_sync.check examples/entity_preflight.exs --json
python3 test/latency.py
python3 test/capacity.py
mix run --no-halt examples/run.exs
```

In another shell run `python3 examples/smoke.py` while Unreal is offline. This client takes the lease, sends a checkpoint, closes without a release, waits 5.3 s, reconnects, checks the single ship's position within 1 cm and attempts a stale write. A failed assertion or timeout exits nonzero. The C++ fixture check needs g++ and Python 3. It tests portable plugin math only.

For the two-entity example, run `iex -S mix run examples/run.exs tank` on the game machine with the first server stopped. It uses a separate `demo.state.tank` store. For a mounted tank use `iex -S mix run examples/run.exs mounted` with the mounted Actor class. This mode uses `demo.state.mounted`. The single-vessel smoke client only works with the default server.

For interactive development use `iex -S mix run examples/run.exs` instead of running a second server. Check `ActorSync.status(Demo.World)` twice a few seconds apart. The ship advances even when no peer is present. The demo stores trusted local Erlang terms in `demo.state`. Use the same working directory when restarting. For a fresh flight, stop the service and move the state file to a backup path. The local development key is public. Never forward this port over an unencrypted network.

## Connect a clean Unreal project

1. Run the demo on the game machine, or set up a mutually authenticated TLS tunnel between loopback endpoints. A cloud loopback port is private to that instance. For a local demo the easiest option is to run the same repository locally.
2. Create a UE 5.5 Blank C++ project. Close the editor. Copy the entire `Unreal/ActorSync` directory into `<project>/Plugins/ActorSync`. Regenerate project files, build the Development Editor target and enable Actor Sync in Edit → Plugins. Restart the editor.
3. In Project Settings → Actor Sync enable **Enabled** and **Local Demo**. Leave world `demo` and port 4141. In **Versions** add `vessel` with value 1. In **Classes** map it to the Blueprint below or copy [ProbeVessel.h](test/Probe/Source/Probe/ProbeVessel.h) and [ProbeVessel.cpp](test/Probe/Source/Probe/ProbeVessel.cpp) to your game module and add `"ActorSync"` to its module dependencies before building. Map `vessel` to that class. The C++ example includes a cube hull and following camera. Use a lit level with empty space along +X at Z=0. Remove or lower the floor so it does not intersect the hull. Use one PIE player.
4. Press Play. Expect one hull, one binding, one grant and the mission `outbound`. The debug overlay identifies the session. Inspect the changing X coordinate in the actor transform or with IEx. The default component asks for physics once all members bind. To watch headless motion first, use a placed component with **Request Physics** off and call **Acquire Physics** from Blueprint.
5. Run a standalone game process for the crash test. Terminate only that game process without calling **Release Physics**. Wait over five seconds. Verify `ActorSync.status(Demo.World).owners["ship"]` is `:host`. Relaunch and verify one vessel at its advanced X, with a new session. For a planned transfer call **Release Physics** and wait until the server shows host ownership before quitting. Abrupt teardown uses lease expiry. Restarting the server also requires no game-side reconnect code.

For the Blueprint option create an Actor Blueprint with a movable, physics-capable primitive root with collision, zero damping and gravity disabled. Add String properties `Callsign` and `Mission`. Add **Actor Sync Component** and set **Type Key** to `vessel`. Add two **Bindings** rows for `callsign` → `Callsign` and `mission` → `Mission`, both with writer **Elixir**. Map `vessel` to this class in **Classes**. Leave **Persistent Id** blank on the template. For a placed vessel set it to `ship` on the instance. A second instance with the same ID is rejected. Classes and Versions are local allowlists. Local Demo only controls the development key and overlay. Ensure soft-referenced assets are cooked. For a private deployment disable Local Demo, set the credential source variable name and configure a matching private server key. The client and server only dial or bind IPv4 loopback. The transport flag does not provision or verify an external tunnel.

## Host API

Use `{:actor_sync, path: "../actor-sync"}` as a Mix dependency. Start `{ActorSync, options}` under a supervisor. See [Demo.options/2 and its adapter](examples/demo.exs) for a complete registration. Give each supervised child a unique child spec ID, module name, store and port. A world has one host coordinator and one authenticated runtime.

| Options | Meaning |
|---|---|
| name, world, port, key, transport | Registered module, opaque world, TCP port, secret string and explicit :local_dev or :tls_tunnel |
| host, store, types | Adapter module, its storage argument and a map of type keys to version, binding, fields, commands and events |
| interest | Pure entity predicate, defaults to all. Publish updated entities when membership changes. A live group stays pinned until handoff. |
| interval, heartbeat, lease | 100, 1000 and 5000 ms. Choose a lease at least three heartbeat intervals long and longer than the checkpoint interval. Each group needs fresh samples throughout its lease. |
| clock, mono, rate | Supply unscaled millisecond clocks. The stored wall and simulation clock origins preserve elapsed time across restarts, including downtime. Monotonic lease time stays unscaled. A non-unit rate blocks grants. Use controlled clocks only for tests. |
| rate_change | A rate mismatch stops startup. To change speed without jumping, set `rate_change: :continue` on the transition. The old rate applies until the restart instant. |
| observe | Fast function receiving :fallback, :sample_age or :reject and a value. Send to a separate metrics process for expensive work. |

The full type registry must fit the 65,536-byte welcome line. Startup returns `welcome_too_large` with the worst-case size and limit if it cannot fit. Shorten field names or reduce the registered catalog.

Types support :string, :entity_id, :boolean, :integer and :double. All field schemas require a list of explicit `{wire_name, type, writer}` triples. With `:unreal_while_granted`, Elixir can write whenever the runtime is disconnected or has no live grant. Use `ActorSync.put_fields(server, id, patch)` to edit properties without resending motion. See the [tank example](examples/tank.exs). The two binding policies are :placed_only and :spawn_if_missing. The host adapter loads a map containing :entities keyed by persistent ID, stores the complete updated map atomically and advances an entity to a requested time for :read, :expired or :restart. Advance is pure, so repeated reads do not double-apply elapsed motion. Implement policy for interrupted actions in the host. Report returns `{state, result}` for application records or `{:patch, fields, result}` for a validated update to the reporting entity in :live or :reconcile mode. Treat the effect and its key as a single transaction. Optional create/2 approves a new entity or returns :deny. Never run external side effects inside these pure callbacks.

Use IEx to publish a mission or issue a command. The C++ vessel handles `begin_capture` by setting a local CaptureTarget and returning `target_set`. In Blueprint add `begin_capture` to **Commands**, bind **On Command**, read `target_id` from Arguments → Strings and call **Complete** with the same request ID and the outcome. For a cable event add `cable_snapped` to **Events** and call **Report Event** with that name and `cable_id` in Strings. An empty return indicates a local failure. On Status on the world subsystem carries errors and committed results.

```elixir
ship = ActorSync.status(Demo.World).entities["ship"]
ActorSync.put(Demo.World, put_in(ship, ["fields", "mission"], "tow"))
deadline = ActorSync.status(Demo.World).at + 10_000
ActorSync.command(Demo.World, "capture-1", "ship", "begin_capture",
  %{"target_id" => "payload"}, deadline)
flush()
ActorSync.outcome(Demo.World, "capture-1")
```

The caller receives `{:command, id, :received}`, then a result string or `:unknown`. Check the persistent outcome before attempting recovery. Never reuse a command ID. Use `ActorSync.delete(Demo.World, id)` only for permanent removal after authority returns.

### Typed entities

Use `ActorSync.Entity` to declare fields once and work with ordinary structs. The [complete example](examples/entities.exs) pairs a moving Dredger with a mounted winch.

```elixir
defmodule Demo.Dredger do
  import ActorSync.Entity, only: [entity: 3]

  entity "dredger", version: 1, binding: :spawn_if_missing do
    synced :target, :entity_id, wire: "target_id", authority: :elixir
    synced :grapple_requested_open, :boolean, authority: :elixir, default: false
    synced :grapple_open, :boolean, authority: :unreal_while_granted, default: false
  end

  def request_grapple(world, id, open?) when is_boolean(open?) do
    put_fields(world, id, grapple_requested_open: open?)
  end
end
```

Pass `types: ActorSync.Entity.types([Demo.Dredger, Demo.Winch])` in the host options. Each module's `schema/0` also works alongside hand-written registrations. The declaration accepts the usual `commands`, `events` and `semantics` maps. Every field needs an explicit authority. The struct is available for pattern matching immediately after the block. Supply `id` and all fields without defaults. Defaults apply only to new structs. [Stored data still requires explicit migration](docs/upgrades.md).

```elixir
alias Demo.{Dredger, Winch}

ship = %Dredger{id: "dredger-07", target: "comet-07"}
:ok = Dredger.create(world, ship, motion: motion)
:ok = Winch.create(world, %Winch{id: "winch-07"}, parent_id: ship.id)
:ok = Dredger.request_grapple(world, ship.id, true)
{:ok, latest} = Dredger.fetch(world, ship.id)
```

- `create/3` is atomic. Only one caller can create an ID. A second insert of the same type returns `{:error, :already_exists}`. Bodies take `motion:` and optional `group:` and `grounded:`. A mounted child takes only `parent_id:`.
- `fetch/2` reads a current snapshot by ID. A request can be true while the grapple is still closed. Fetch again for the latest observation. The operation advances only the selected host body during a normal read.
- `put_fields/3` accepts a keyword list or atom-keyed map of local field names. It sends only the named patch to the world. An unauthorized field rejects the entire edit. After confirmed disconnect, Elixir can update delegated fields immediately.
- Calls reject a different registered type for the ID with `:identity` and a stale field contract with `:schema`. A local rename can retain its old wire name via `wire:`. The map-based API, storage format and protocol remain usable.

In a C++ actor constructor, include `ActorSyncBinding.h` and use the optional member-checked helper. Blueprint binding arrays still work.

```cpp
Sync->TypeKey = TEXT("dredger");
Sync->Bindings = {
    ACTOR_SYNC_FIELD("target_id", TargetId, Elixir),
    ACTOR_SYNC_FIELD("grapple_requested_open", bRequestOpen, Elixir),
    ACTOR_SYNC_FIELD("grapple_open", bGrappleOpen, UnrealWhileGranted)
};
```

See [the game actors](test/Probe/Source/Probe/EntityProbe.cpp) and [the test runner](LOCAL-UNREAL.md#typed-dredger-and-winch). The game supplies the actual properties, motor behavior and attachment rules.

### Independent bodies and shared handoffs

Omit `"group"` when publishing a new independent body. Its group defaults to its entity ID. Later calls to `put/2` that omit the group keep the current membership. To start multiple bodies in one group, give them the same explicit group string. Reserve distinct names for shared groups to avoid accidentally matching another body's default. Use a separate demo store for this example.

When copying an existing body, remove the copied group to give the new body its own grant.

```elixir
second = Map.delete(%{ship | "entity_id" => "escort"}, "group")
[x, y, z] = second["motion"]["p"]
ActorSync.put(Demo.World, put_in(second, ["motion", "p"], [x, y + 20, z]))
```

Use `ActorSync.regroup/3` to change a physical body's group. A direct group change through `put/2` still returns `{:error, :identity}`. Release both groups in Unreal and wait for host ownership before joining. After releasing the shared grant, split the escort back out using its own ID.

```elixir
# Join the ship's existing group after both releases.
:ok = ActorSync.regroup(Demo.World, "escort", "flight")

# Later, after releasing the shared grant.
:ok = ActorSync.regroup(Demo.World, "escort", "escort")
```

If either group still has a grant, the call returns `{:error, :busy}` without changing membership. After disconnect, wait for lease expiry even if Elixir can already edit the fields. Each body keeps its own motion. Mounted children follow their parent automatically and keep their field bindings. Use `reparent/3` to move a child to a different body. The game controls docking, towing and physical constraints. Once Unreal applies the new snapshot, call **Acquire Physics** on each physical body you want to resume, including both bodies after a split.

Data-backed and registered processes publish through the same put API. A replacement process should look up its durable ID and current state before publishing. Process exit does not delete anything. See the Registry test in [session_test.exs](test/session_test.exs). The library has no automatic Registry watcher. Owners must publish changes.

## Current limits

- The demo models constant linear velocity and grounded or sleeping bodies in world frame 0. It does not model tow constraints, angular integration or a general mission engine. The sample host approves Cargo Arrived for shipment-1 only from ship on its outbound mission after an accepted checkpoint under the current grant reaches X ≥ 150 m. The host records at most one delivery for that shipment, even across event IDs. Late reports enter manual reconciliation. No gameplay completion is inferred on fallback.
- The plugin supports explicit Actor property bindings. The example game provides the vessel properties, command handler and event wrappers. Unavailable classes stay pending. There is no read-only observer role.
- Active grants require full-group checkpoints fitting one line. The server allows 16 connections and 500 incoming messages per second per connection. The host reserves room for control messages. At the default heartbeat, 100 ms permits 40 independent grants and 200 ms permits 80. Check `ActorSync.status(server).max_groups` and `.active_groups` or Unreal's **Max Groups** and **Deferred Groups**. Excess groups stay with Elixir until a slot opens. Choose the cadence to fit the workload and keep unrelated actors in separate groups. The demo synchronously replaces the whole state file on each mutation. Use transactional host storage for production and define retention for deduplication records.
- The outbox uses local files, synchronous disk writes and a single active sender. Network waits and JSON parsing run on a worker. Asset loading and object creation still run on the game thread. Long stalls, level streaming and real physics need validation in the engine.

See [Upgrading a persistent world](docs/upgrades.md) for the offline CI check, explicit migrations, mixed-version reconnects and **Validate Bindings Now** in Blueprint.
