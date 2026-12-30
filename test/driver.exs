Code.require_file("../examples/demo.exs", __DIR__)

# Fault injection stays in the test adapter. Neither the demo nor production
# clients can trigger these barriers over the network.
defmodule Driver do
  defdelegate load(path), to: Demo
  defdelegate advance(e, t, why), to: Demo
  defdelegate report(d, m, mode), to: Demo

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

  def status(path) do
    s = ActorSync.status(Demo.World)
    d = Demo.load(path)

    %{
      session: s.session,
      connected: s.connected,
      owner: to_string(s.owners["ship"]),
      ship: s.entities["ship"],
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

[path, port] = System.argv()

{:ok, _} =
  ActorSync.start_link(
    Demo.options(path,
      port: String.to_integer(port),
      host: Driver,
      interest: fn e -> e["fields"]["mission"] != "hidden" end
    )
  )

Driver.reply(%{listening: true})

for line <- IO.stream(:stdio, :line) do
  case String.trim(line) do
    "status" ->
      Driver.reply(Driver.status(path))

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
