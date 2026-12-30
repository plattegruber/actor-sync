# ADR 001 and Actor Sync wire v1

Target Elixir 1.18 / OTP 27 and Unreal 5.5 desktop. Use one ordered stream per world. UTF-8 JSON lines fit OTP JSON and Unreal Json without a dependency or a custom WebSocket stack. TCP head-of-line blocking is a cost. Bound line size to 65536 bytes including LF, cap queued messages and reconnect on gaps. See benchmarks for sizing. Only explicit local development or the loopback ends of a mutually authenticated TLS tunnel may carry plaintext. Never expose the port publicly.

Before saving or recovering any world state the server encodes a worst-case welcome for the entire registered catalog. This includes the envelope, versions, field manifest, a maximally escaped 128-byte hello reference, the widest protocol timestamp, poses=false and LF. A line of exactly 65,536 bytes is valid. A larger one stops startup with `welcome_too_large`, the byte count and limit. Reduce the catalog or shorten names. Hiding entities leaves the manifest unchanged. Wire v1 has no multipart manifest.

Every object has v (1), kind, world, session (empty in hello), id (opaque message ID). Responses use ref for correlation. IDs are case sensitive strings, 1–128 bytes. Use integral JSON numbers in [0,2^53-1], UTC Unix milliseconds for simulation time (at), monotonic durations locally. Ignore extra envelope keys. Reject incompatible versions or required schemas. Add optional fields within v1, negotiate a new version for changed semantics or units.

```
disconnected -> hello -> welcome -> begin -> item* -> end -> ready
                              ^            refresh <---- gap
pending -> bound -> acquire -> grant -> sample* -> release -> released
                                 |                     |
                                 +--- lease expired -> host
```

hello carries key, role physics and schemas (type to integer). welcome assigns a fresh session and returns lease, heartbeat, interval (ms), at and schemas. One runtime only. begin/end bracket a complete replacement at rev. item carries entity. Stage until end. Subsequent put(entity) and delete(entity_id) advance world rev by exactly one per mutation. Ignore repeats, request refresh on gaps. Server serializes snapshot and subsequent mutations. Replace on reconnect. Entity includes entity_id, type, schema, binding, group, rev, fields and either motion or parent_id. Host selects the visible set. A process replacement republishes by stable ID. Camera visibility has no protocol meaning.

acquire(group,rev) declares all members ready. grant(group,token,at,bodies) supplies state keyed by entity ID. sample/release include group, token, increasing seq, at and complete bodies. released confirms release. ping/pong renews the session. Each group must independently supply a valid checkpoint within every lease interval. Timeouts use monotonic time. Disconnect retains grants until expiry. Never retry old poses. On long stalls stop physics and reconnect. Use server time plus elapsed local time with half measured RTT correction, reject future samples beyond 250 ms. Lease safety must account for network delay.

Motion uses Unreal left-handed +X forward +Y right +Z up, doubles. p in frame-relative meters, q unit quaternion [x,y,z,w], v frame-relative m/s, w world-axis rad/s relative to nonrotating frame, sleeping boolean, at ms, frame and origin revision. Demo accepts world/0 only. To rebase subtract the origin position and velocity before transmission, multiply p and v by 100 for Unreal. Snap on grants, teleports and large errors. Smooth only presentation.

command(entity_id,name,args,deadline,expected) uses id as request key. receipt and result use ref. Timeout without completion means unknown, never automatically repeat. event(entity_id,name,args,at,token) uses stable id until committed. committed returns prior result on retry. Expired reports require reconciliation. error(reason,ref) is machine readable. No implicit permanent changes from physics or disconnects.

## Simulation time across restarts

The host saves `:simulation_clock` alongside the entities. It contains `:wall_ms`, `:simulation_ms` and `:rate`. Simulation time is the saved simulation instant plus the rounded product of elapsed wall milliseconds and rate. A same-rate restart reuses the origin, so downtime counts at that rate. A paused world stays paused. Monotonic lease deadlines remain independent and a restart fences all old grants.

Opening the store with a different rate returns `rate_mismatch` before writing. To change rate deliberately pass `rate_change: :continue` with the new rate. The host evaluates the old mapping at startup and anchors the new mapping at that point. A subsequent 1× clock can therefore have an offset from UTC. Use `ActorSync.status(server).at` as the current simulation time for command deadlines.

Older stores without this mapping initialize it once using the wall clock at first upgraded startup. Prior non-unit elapsed time cannot be reconstructed from a missing origin. If the old reference instants are known, include them in the application storage migration before opening the store. Preserve the complete host state on every save.

## Changing group membership

The Elixir host resolves an omitted group to the existing membership or, for a new physical body, its entity ID. Children inherit the physical parent's group. The store and every transmitted entity carry the resolved string. A group names the set handed off together. Each physical member retains a distinct motion record.

Only the host can regroup a body. Both source and destination must have no outstanding grant. A change commits the body and all its mounted children at one new world revision. A connected runtime receives a complete visible snapshot so it never applies a parent and child with different groups. Acknowledge each end as usual. Only the latest acknowledgement enables acquisition. An acquire racing the change receives `stale_baseline` for the old revision and can retry after the new snapshot. Continue checkpointing unrelated grants during synchronization. A fresh acquisition always issues a new token, even when reusing an earlier group name.

## Grant capacity

Welcome advertises `max_groups`. This limits simultaneous independent groups, including pending final releases. A group with multiple bodies and attached children consumes one slot. Each acquired group sends one sample per interval. For a 500 message/s connection, the sample budget is the smaller of 400 and the space left after reserving 90 control messages and `ceil(1000 / heartbeat_ms)` pings per second. Divide by `ceil(1000 / interval_ms)` and round down. Clamp the result to 0–128 groups to bound simultaneous queue bursts. A zero limit allows host-only motion.

An excess acquire returns an error with reason `capacity`, ref, group, interval and max_groups. It leaves the other grants and the connection intact. Unreal counts in-flight requests, sends at most 16 new acquisitions per 250 ms and defers excess groups locally until a slot opens. The subsystem reports Deferred Groups and emits a capacity notice. Stalled grants still expire. The 500-message limit remains in force for clients that exceed the combined traffic budget. Storage latency, bandwidth and unusually heavy event traffic can impose tighter limits.

## Wire details

All messages use the envelope above, including errors. The normative peer examples are in [the independent client](../examples/smoke.py) and [v1 fixture](../fixtures/v1.json). Sequence numbers start at 1. Session and grant tokens are random 144-bit base64url strings. Names and IDs compare exactly, with no normalization. Each endpoint is scoped to one world. A key authenticates that world's single physics role. The plugin accepts only the configured classes. Only registered typed arguments and full eight-key motion objects are valid writes. Finite vector entries must have absolute magnitude below 10^15 and quaternion squared length must differ from 1 by less than 10^-5.

| Kind | Fields beyond the envelope | Handling |
|---|---|---|
| hello | key, role, schemas, optional poses boolean | The server requires each configured type at its declared integer schema version. Other offered types are ignored. |
| welcome | ref, lease, heartbeat, interval, at, schemas, max_line, max_groups, poses | Establishes session. No implicit grant. |
| begin / item / end | rev, count / entity / rev | One item per line. The receiver must reject duplicate IDs and incomplete snapshots. Discard partial stages. Echo the end id as ref in ready. |
| ready / refresh | ref / none | Refresh replaces the set. Release active groups first, or reconnect. |
| put / delete / leave / cursor | rev plus entity / entity_id / entity_id / nothing | Leave is reversible. Cursor advances past a hidden change. Deletion reserves the ID forever. |
| poses | rev, bodies | Optional host-only visual samples in batches of 64, discard on revision mismatch. |
| acquire / grant | group, rev / group, bodies, token, at, ref | The applied world revision must match the host. The keys of bodies are exactly the physical members. Attached children participate through properties. Only fully visible, ungrounded groups qualify. |
| sample / release | group, token, seq, at, bodies | Each body's at equals envelope at. Sequence strictly increases, time never decreases. Reject samples at least a lease old or over 250 ms ahead. There is no sample acknowledgement. |
| released | ref, group | Retry the exact release until acknowledged or session loss. Last successful release per group is cached. |
| ping / pong | none / ref, at | Server extends session lease on ping. Accepted checkpoints renew the per-group deadline. One stalled group closes the whole session and returns every group to the host. |
| create / created | type, args / ref, entity_id | Optional pure host approval. Same request ID yields the same assigned ID. |
| command / receipt / result | entity_id, name, args, deadline, expected (nullable) / ref / ref, result | Result string includes application outcomes, rejected or expired. Session loss resolves pending calls to unknown and fences late replies. Unknown if no result in time. |
| event / committed | entity_id, name, args, at, optional token / ref, result | Use a unique immutable event ID. Result strings in the sample are recorded or pending_review. |
| error | reason, ref | Examples include authentication, world, schema, busy, baseline, not_ready, invalid_grant, stale, motion, invalid_event and unsupported. |

While a grant is active the entire group remains visible. Lease renewal uses the server's monotonic receipt time. The client tracks up to 64 outstanding ping IDs per connection. Each pong credits its own send time, retiring older IDs. Unknown, duplicate and prior-session replies never extend the lease. The client uses the send time of the last acknowledged heartbeat and stops at 80% of the lease, including on the first tick after a stall. It never transmits old session queues after reconnection. Reconnect delay starts at 250 ms, doubles to a 15 s base, and uses ±25% jitter. A late checkpoint from a prior session is rejected regardless of its sequence. A world restart drops all leases immediately and advances saved checkpoints once before accepting connections. Configured rates of 1× assume an honest live clock.

The local outbox writes a temporary file then renames it under Saved/ActorSync before sending. It retries every two seconds across sessions until committed and retains rejected reports for manual review. A new event fails visibly at 128 pending files. An unrecorded event cannot be recovered. The host example persists the result and effect in one replacement file. It preserves identities, revisions, tombstones, command outcomes, grant checkpoints and event keys across process restarts. Connection queues, receipt notifications and waiters are volatile. The demo assumes a single writer and a trusted local directory, with no power-loss guarantee.

Wire compatibility requires retaining the same ID, cursor, time and grant semantics in any future binary codec. By default versions must match. See [the upgrade guide](upgrades.md) for the opt-in previous-client view when adding only Elixir-owned fields. Drain leases and back up host data and pending reports before an incompatible upgrade. Migrate host storage explicitly before restarting. No automatic migration or version downgrade is provided.


### Prototype upgrade

Upgrade the pre-release peers together. The earlier prototype lacked begin.count and acquire.rev. This build requires both and rejects stale acquisition with stale_baseline. A release is idempotent only for the same token, ID, sequence, time and bodies. Event and creation retries must preserve the original payload including any original grant, regardless of session changes. Conflicting retries return id_conflict. Legacy event and creation records without a payload fingerprint cannot be verified and require reconciliation. Do not discard old ledgers to clear a conflict.

Use a distinct store for each world and run exactly one service per store. Stored world IDs are checked at startup. Port reservation prevents a duplicate launch on the same address from rewriting live state. Deployments on different hosts or ports need their own storage fencing. The demo file adapter provides no distributed lock.

## Explicit field bindings v1

A client declares `"field_bindings":1` in hello. A world with delegated fields requires that capability. Welcome includes a field_bindings object keyed by type and field, each with type and writer. Host configuration requires a list of explicit triples for all types, including host-only types. Rebuild the plugin with a matching server that sends the manifest. Clients validate bindings against the local Actor class and the negotiated schema before applying properties.

The snapshot and ordinary put contain all fields in the negotiated view. The welcome schemas and field_bindings also use this view. Schema errors include type, host_version and client_version when available. A connected writer ignores inbound copies of its delegated properties during physics. Grant adds `properties` keyed by entity ID containing exactly the delegated fields, e.g. `{"tank-1":{"valve_actual_open":false}}`. Apply that baseline before enabling physics. Every sample and release includes the same complete set with current values. Empty properties can be omitted when the group has none. An invalid type, absent field, extra field or unauthorized entity rejects the entire checkpoint including motion. Checkpoints are ordered by grant sequence. Host edits advance the world revision and use normal put delivery.

A confirmed session loss fences the old socket immediately. Elixir may then edit all fields, including those marked unreal_while_granted. The existing motion lease can still delay granting a replacement. With a silent partition, takeover waits for expiry. On return the authoritative snapshot and new grant replace all offline local changes. A host patch that races an active grant fails atomically with field_authority.

Commands and events carry flat argument objects. The game declares allowed names on each component. Strings and entity IDs use Strings, numbers use Numbers, and booleans use Flags. The host checks the exact argument keys and types. An event is a request. Only host policy can produce a field patch from it. A successful patch updates the entity, revision, event fingerprint and result in one save, then sends put followed by committed. Replaying the same request returns only committed. Changed payloads using the same ID fail with id_conflict.

## Attached children

Clients that can bind field-only children send `"attached_fields":1` in hello. An older peer receives `attached_fields_required` if the world contains any such child. Adding a child while an incompatible client is connected also fails. Standalone worlds still accept existing peers.

A child item or put includes a stable entity_id, a parent_id naming one physical entity and that parent's group. It has no motion or grounded flag. The host rejects invalid parents, nested children and conflicting groups. All members must be visible and bound to acquire the group. Grants, samples and releases carry only physical members in bodies. The full set of delegated properties still covers both physical and attached members. Supplying a child pose or omitting any delegated field invalidates the entire checkpoint. Host poses and advance callbacks cover physical bodies only.

Reparenting after release is a revisioned put under the same child ID. No prior token remains valid for new samples. The new grant supplies the latest delegated baseline. The client resolves the parent locally by ID and leaves the socket, relative transform and any attachment behavior to the application.
