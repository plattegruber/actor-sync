Code.require_file("demo.exs", __DIR__)
{:ok, supervisor} = ActorSync.start_link(Demo.options("demo.state"))
Process.unlink(supervisor)
IO.puts("ActorSync demo on loopback port 4141")
