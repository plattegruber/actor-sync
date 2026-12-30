Code.require_file("demo.exs", __DIR__)

{opts, mode} =
  case System.argv() do
    ["mounted"] -> {Demo.with_tank(Demo.options("demo.state.mounted")), :mounted}
    ["tank"] -> {Demo.with_tank(Demo.options("demo.state.tank")), :standalone}
    _ -> {Demo.options("demo.state"), nil}
  end

{:ok, supervisor} = ActorSync.start_link(opts)
if mode, do: :ok = Demo.ensure_tank(Demo.World, mode)
Process.unlink(supervisor)
IO.puts("ActorSync demo on loopback port 4141")
