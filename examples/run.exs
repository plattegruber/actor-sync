Code.require_file("demo.exs", __DIR__)
tank = System.argv() == ["tank"]

opts =
  if tank, do: Demo.with_tank(Demo.options("demo.state.tank")), else: Demo.options("demo.state")

{:ok, supervisor} = ActorSync.start_link(opts)
if tank, do: :ok = Demo.ensure_tank(Demo.World)
Process.unlink(supervisor)
IO.puts("ActorSync demo on loopback port 4141")
