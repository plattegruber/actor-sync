defmodule ActorSync do
  @moduledoc "One supervised loopback endpoint and authority coordinator per world."
  use Supervisor
  def start_link(options), do: Supervisor.start_link(__MODULE__, options)

  @doc """
  Validate an offline store upgrade. Pass :commit as the third argument to
  save the whole validated snapshot once. The caller must hold exclusive
  access to the store. See ActorSync.Migration for step definitions.
  """
  def migrate(opts, steps, mode \\ :dry_run), do: ActorSync.Migration.run(opts, steps, mode)

  def init(opts) do
    true = Keyword.fetch!(opts, :transport) in [:local_dev, :tls_tunnel]
    true = byte_size(Keyword.fetch!(opts, :key)) > 0
    name = Keyword.fetch!(opts, :name)
    tasks = Module.concat(name, Connections)

    Supervisor.init(
      [
        {ActorSync.World, opts},
        {Task.Supervisor, name: tasks, max_children: 16},
        {ActorSync.Listener, {name, tasks}}
      ],
      strategy: :rest_for_one
    )
  end

  @doc """
  Atomically update named properties by ID. Delegated properties are writable
  by the host after confirmed disconnect, release, or expiration. A mixed
  update containing an unauthorized field fails in full.
  """
  def put_fields(server, id, patch), do: GenServer.call(server, {:put_fields, id, patch})

  @doc """
  Publish a body with motion, or a field-only child with parent_id instead.
  A new body's group defaults to its entity ID. Omitting the group on edits
  preserves membership. A child inherits its physical parent's handoff group.
  """
  def put(server, entity), do: GenServer.call(server, {:put, entity})

  @doc """
  Move one physical body and its mounted children to a handoff group.
  Pass the body's own ID to split it back out. Returns {:error, :busy}
  while either group has a grant, including during disconnect recovery.
  """
  def regroup(server, id, group), do: GenServer.call(server, {:regroup, id, group})

  @doc "Move an existing field-only child after both groups have returned to the host."
  def reparent(server, id, parent_id), do: GenServer.call(server, {:reparent, id, parent_id})

  def delete(server, id), do: GenServer.call(server, {:delete, id})
  def status(server), do: GenServer.call(server, :status)

  def outcome(server, id), do: GenServer.call(server, {:outcome, id})

  def command(server, id, target, name, args, deadline, expected \\ nil),
    do: GenServer.call(server, {:command, id, target, name, args, deadline, expected, self()})
end

defmodule ActorSync.Host do
  @moduledoc """
  Host-owned durable state. load returns a map with entities keyed by persistent ID.
  save must atomically persist the entire updated map or raise. advance and
  report are pure. Resolve a registered entity by ID outside these callbacks
  and publish replacements through ActorSync.put/2. Return {state, result}
  for application records or {:patch, fields, result} for an atomic change
  to the reporting entity. The patch uses the same checks as put_fields/3.
  """
  @callback load(term()) :: map()
  @callback save(term(), map()) :: :ok
  @callback advance(map(), integer(), atom()) :: map()
  @callback create(map(), map()) :: {:ok, map()} | :deny
  @optional_callbacks create: 2
  @callback report(map(), map(), atom()) :: {map(), term()} | {:patch, map(), term()}
end
