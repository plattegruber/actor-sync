Code.require_file("entities.exs", __DIR__)
types = ActorSync.Entity.types([Demo.Dredger, Demo.Winch])

%{
  released: types,
  candidate: types,
  game:
    System.get_env("ACTOR_SYNC_EXPORT", "fixtures/entity-ue59.json")
    |> File.read!()
    |> JSON.decode!()
}
