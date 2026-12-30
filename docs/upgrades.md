# Upgrading a persistent world

## Offline store migration

Keep a backup and stop all writers after releasing every grant. Hold your application's exclusive storage lock across the entire operation. The local name check cannot detect another node, process name or port using the same store. Use a read-only load and an atomic save implementation. A commit reloads the store, recomputes the migration and calls the host's `save/2` once if anything changed. If the adapter cannot commit, it must leave the old snapshot intact and raise.

Pass normal world options with the **target** type registrations. Use a map keyed by type and source version. Each step advances exactly one version. The following example assumes the target tank version is 3.

```elixir
steps = %{
  {"fuel_tank", 1} => {:defaults, %{"temperature" => 20.0}},
  {"fuel_tank", 2} => fn _id, fields ->
    {:ok, Map.update!(fields, "temperature", &(&1 + 273.15))}
  end
}
{:ok, preview} = ActorSync.migrate(options, steps)
IO.inspect(preview)
# After reviewing the counts and taking a backup
{:ok, result} = ActorSync.migrate(options, steps, :commit)
```

Defaults fill absent keys only. Zero, false and existing invalid values survive for validation. Use a pure function of ID and fields for domain conversions, returning `{:ok, new_fields}` or `:error`. Missing steps, exceptions, invalid results, pending grants and downgrades block the entire upgrade. The service checks the final records against the target world using startup validation. Intermediate versions are application-defined. No listener starts and no lease recovery runs. Only fields and schema versions are replaced. The clock, revisions, IDs, relationships, motion, pending reports and retry ledgers are preserved.

Start the upgraded world normally after commit. Startup never executes migrations. Running the same migration against an already upgraded store returns zero changed rows. See `mix test --only upgrade` for the failure, restart and event replay tests.

## Serving the previous game build

Keep an immutable copy of the released type declaration. Add the new field to the current schema and increase its version. For a v1 tank upgraded to v2 with an extra Elixir-owned temperature, opt in with the prior declaration.

```elixir
prior = Demo.Tank.schema()
current = %{prior | version: 2, fields: [{"temperature", :double, :elixir} | prior.fields]}
options = Demo.options(path) |> Demo.with_tank()
options = put_in(options, [:types, "fuel_tank"], current)
options = Keyword.put(options, :compatible_types, %{"fuel_tank" => prior})
```

1. Stop the old host and game after draining grants. Migrate the store to v2 using only the first migration step above.
2. Start the new host with these options. An old game may now reconnect. Its welcome, snapshots and put messages contain the v1 schema and fields. Status, events, field checks, samples and storage use the complete host state. The v1 game still owes every delegated property on every checkpoint.
3. Release and disconnect v1, then connect v2 to receive the complete state. Remove the compatibility entry when old builds retire.

Exact versions remain the default. Each type supports one explicit older declaration with identical existing fields, writers, binding policy, delegated set, commands, events and other schema metadata. Only additions owned by Elixir qualify. A schema rejection reports the type and host and client versions. The host trusts the application's archived declaration. Never reconstruct it from a peer request.

A newer game connecting to an older host, changed units, removed fields, new required types or changes to delegated data require a coordinated deployment. Migrate persisted data separately. Never downgrade the store by pointing old code at a newer snapshot.
