Code.require_file("../examples/demo.exs", __DIR__)

# Fault injection stays in the test adapter. Neither the demo nor production
# clients can trigger these barriers over the network.
defmodule Driver do
  # A disposable in-memory store isolates transport cadence from disk latency.
  def fleet(path) do
    ship = Demo.load(path).entities["ship"]

    entities =
      Map.new(1..60, fn i ->
        id = "body-#{i}"
        e = %{ship | "entity_id" => id, "group" => id}
        {id, put_in(e, ["motion", "p"], [100.0, i * 4.0, 0.0])}
      end)

    :ets.new(:fleet, [:named_table, :public])
    :ok = save(:fleet, %{entities: entities})
    :fleet
  end

  def load(:fleet), do: :ets.lookup_element(:fleet, :state, 2)
  def load(path), do: Demo.load(path)
  defdelegate advance(e, t, why), to: Demo
  defdelegate report(d, m, mode), to: Demo

  def save(:fleet, d) do
    true = :ets.insert(:fleet, {:state, d})
    :ok
  end

  def save(path, d) do
    pause(path, "before")
    Demo.save(path, d)
    pause(path, "after")
    :ok
  end

  defp pause(path, phase) do
    if File.exists?(path <> "." <> phase) do
      File.rm!(path <> "." <> phase)
      reply(%{paused: phase})
      Process.sleep(:infinity)
    end
  end

  def reply(data), do: IO.puts("SYNC " <> JSON.encode!(data))

  def status(:fleet) do
    s = ActorSync.status(Demo.World)
    seqs = Enum.map(load(:fleet).grants, fn {_, grant} -> grant.seq end)
    {_, queue} = s.queue || {:message_queue_len, 0}

    %{
      connected: s.connected,
      session: s.session,
      owners: s.active_groups,
      limit: s.max_groups,
      count: map_size(s.entities),
      queue: queue,
      rejections: s.rejections,
      minimum: Enum.min(seqs, fn -> 0 end)
    }
  end

  def status(path) do
    s = ActorSync.status(Demo.World)
    d = Demo.load(path)
    group = get_in(s.entities, ["tank-1", "group"])

    %{
      session: s.session,
      connected: s.connected,
      owner: to_string(s.owners["ship"]),
      ship: s.entities["ship"],
      tank: get_in(s.entities, ["tank-1", "fields"]),
      sibling: get_in(s.entities, ["tank-2", "fields"]),
      tank_seq: get_in(d, [:grants, group, :seq]) || 0,
      tank_parent: get_in(s.entities, ["tank-1", "parent_id"]),
      valve_writer: get_in(s.field_owners, ["tank-1", "valve_actual_open"]),
      bodies: get_in(d, [:grants, "flight", :body_ids]) || [],
      count: map_size(s.entities),
      rejections: s.rejections,
      members: get_in(d, [:grants, "flight", :ids]) || [],
      sequence: get_in(d, [:grants, "flight", :seq]) || 0,
      deliveries: Map.get(d, :deliveries, []),
      pending: length(d.pending),
      reports: map_size(d.reports)
    }
  end
end

[path, port | args] = System.argv()
mounted = args in [["mounted"], ["siblings"]]
tank = mounted or args == ["tank"]

{store, interval} =
  case args do
    ["fleet", cadence] -> {Driver.fleet(path), String.to_integer(cadence)}
    _ -> {path, 100}
  end

opts =
  Demo.options(store,
    interval: interval,
    port: String.to_integer(port),
    host: Driver,
    interest: fn e -> e["fields"]["mission"] != "hidden" end
  )

{:ok, _} = ActorSync.start_link(if tank, do: Demo.with_tank(opts), else: opts)

if tank,
  do: :ok = Demo.ensure_tank(Demo.World, if(mounted, do: :mounted, else: :standalone))

if args == ["siblings"] and not Map.has_key?(ActorSync.status(Demo.World).entities, "tank-2") do
  sibling =
    Demo.Tank.mounted("ship")
    |> Map.put("entity_id", "tank-2")
    |> put_in(["fields", "fuel_liters"], 12.0)

  :ok = ActorSync.put(Demo.World, sibling)
end

Driver.reply(%{listening: true})

for line <- IO.stream(:stdio, :line) do
  case String.trim(line) do
    "status" ->
      Driver.reply(Driver.status(store))

    "capture" ->
      deadline = ActorSync.status(Demo.World).at + 10_000

      :ok =
        ActorSync.command(
          Demo.World,
          "probe-capture",
          "ship",
          "begin_capture",
          %{"target_id" => "payload"},
          deadline
        )

      receive do
        {:command, "probe-capture", :received} -> :ok
      after
        3000 -> raise "missing command receipt"
      end

      receive do
        {:command, "probe-capture", result} -> Driver.reply(%{capture: result})
      after
        3000 -> raise "missing command result"
      end

    "consume" ->
      :ok = ActorSync.put_fields(Demo.World, "tank-1", %{"fuel_liters" => 75.0})
      Driver.reply(%{consumed: true})

    "open_valve" ->
      :ok =
        ActorSync.put_fields(Demo.World, "tank-1", %{
          "fuel_liters" => 60.0,
          "valve_requested_open" => true
        })

      Driver.reply(%{requested: true})

    "mixed_edit" ->
      {:error, :field_authority} =
        ActorSync.put_fields(Demo.World, "tank-2", %{
          "fuel_liters" => 99.0,
          "valve_actual_open" => true
        })

      Driver.reply(%{denied: true})

    "fallback" ->
      :ok =
        ActorSync.put_fields(Demo.World, "tank-1", %{
          "fuel_liters" => 45.0,
          "valve_requested_open" => false,
          "valve_actual_open" => false
        })

      if args == ["siblings"] do
        :ok =
          ActorSync.put_fields(Demo.World, "tank-2", %{
            "fuel_liters" => 15.0,
            "valve_actual_open" => true
          })
      end

      Driver.reply(%{closed: true})

    "hide_tow" ->
      ship = ActorSync.status(Demo.World).entities["ship"]

      tow =
        ship
        |> Map.put("entity_id", "tow")
        |> put_in(["fields", "mission"], "hidden")
        |> update_in(["motion", "p"], fn [x, y, z] -> [x, y + 20, z] end)

      :ok = ActorSync.put(Demo.World, tow)
      Driver.reply(%{hidden: true})

    "reveal_tow" ->
      tow = ActorSync.status(Demo.World).entities["tow"]
      :ok = ActorSync.put(Demo.World, put_in(tow, ["fields", "mission"], "return"))
      Driver.reply(%{revealed: true})

    "mission" ->
      ship = ActorSync.status(Demo.World).entities["ship"]
      :ok = ActorSync.put(Demo.World, put_in(ship, ["fields", "mission"], "return"))
      Driver.reply(%{updated: true})
  end
end
