Code.require_file("demo.exs", __DIR__)
types = Demo.options(nil) |> Demo.with_tank() |> Keyword.fetch!(:types)

%{
  released: types,
  candidate: types,
  game: System.fetch_env!("ACTOR_SYNC_EXPORT") |> File.read!() |> JSON.decode!()
}
