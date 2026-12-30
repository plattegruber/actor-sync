Code.require_file("demo.exs", __DIR__)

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

  def grapple_state(%__MODULE__{grapple_open: true, grapple_requested_open: true}), do: :open
  def grapple_state(%__MODULE__{grapple_open: false, grapple_requested_open: false}), do: :closed
  def grapple_state(%__MODULE__{grapple_requested_open: true}), do: :opening_requested
  def grapple_state(%__MODULE__{grapple_requested_open: false}), do: :closing_requested
end

defmodule Demo.Winch do
  import ActorSync.Entity, only: [entity: 3]

  entity "winch", version: 1, binding: :spawn_if_missing do
    synced :setpoint_m, :double, authority: :elixir, default: 0.0
    synced :line_m, :double, authority: :unreal_while_granted, default: 0.0
  end
end

defmodule Demo.Flight do
  @behaviour ActorSync.Host
  alias Demo.{Dredger, Winch}

  def options(path, port) do
    Demo.options(path,
      host: __MODULE__,
      port: port,
      types: ActorSync.Entity.types([Dredger, Winch])
    )
  end

  def seed(world) do
    motion = %{
      "frame" => "world",
      "origin" => 0,
      "at" => ActorSync.status(world).at,
      "p" => [100, 0, 0],
      "v" => [10, 0, 0],
      "q" => [0, 0, 0, 1],
      "w" => [0, 0, 0],
      "sleeping" => false
    }

    ship = %Dredger{id: "dredger-07", target: "comet-07"}
    :ok = Dredger.create(world, ship, motion: motion)
    :ok = Winch.create(world, %Winch{id: "winch-07"}, parent_id: ship.id)
  end

  # Reuse the repo's file adapter and constant-velocity fallback.
  @impl true
  def load(path), do: if(File.exists?(path), do: Demo.load(path), else: %{entities: %{}})
  @impl true
  defdelegate save(path, snapshot), to: Demo
  @impl true
  defdelegate advance(entity, time, reason), to: Demo
  @impl true
  def report(state, _, _), do: {state, "denied"}
end
