defmodule ActorSync.Fields do
  @moduledoc """
  Normalizes explicit field declarations. The Elixir host is the fallback
  writer whenever there is no connected holder of a live group grant.
  """

  import ActorSync.Motion, only: [id?: 1, typed?: 2]

  @kinds [:string, :entity_id, :boolean, :integer, :double]
  def kind?(type), do: type in @kinds

  # Compute at module compilation and world startup only. Local names,
  # declaration order and construction defaults do not affect the wire shape.
  def signature(schema) do
    data = {schema.version, schema[:binding], schema.contract, schema[:semantics]}
    :crypto.hash(:sha256, :erlang.term_to_binary(data, [:deterministic]))
  end

  def prepare(types) do
    Map.new(types, fn {name, schema} ->
      rows = Map.get(schema, :fields)

      unless is_list(rows) do
        raise ArgumentError,
              "#{name}: expected a list of {field, type, writer}, got #{inspect(rows)}"
      end

      contract =
        Enum.reduce(rows, %{}, fn
          {key, type, writer}, acc ->
            unless id?(key) and kind?(type) and
                     writer in [:elixir, :unreal_while_granted] and not Map.has_key?(acc, key) do
              raise ArgumentError,
                    "#{name}.#{inspect(key)}: invalid or duplicate field #{inspect({type, writer})}"
            end

            Map.put(acc, key, %{type: type, writer: writer})

          row, _ ->
            raise ArgumentError, "#{name}: expected {field, type, writer}, got #{inspect(row)}"
        end)

      fields = Map.new(contract, fn {key, f} -> {key, f.type} end)

      delegated =
        for {key, %{writer: :unreal_while_granted}} <- contract, into: %{}, do: {key, fields[key]}

      {name, Map.merge(schema, %{fields: fields, contract: contract, delegated: delegated})}
    end)
  end

  def manifest(types) do
    Map.new(types, fn {name, schema} ->
      {name,
       Map.new(schema.contract, fn {key, f} ->
         {key, %{"type" => Atom.to_string(f.type), "writer" => Atom.to_string(f.writer)}}
       end)}
    end)
  end

  def active?(s, e), do: s.peer != nil and Map.has_key?(s.d.grants, e["group"])

  def owners(s, e) do
    granted = active?(s, e)

    Map.new(s.types[e["type"]].contract, fn {key, f} ->
      {key, if(granted and f.writer == :unreal_while_granted, do: :unreal, else: :elixir)}
    end)
  end

  def allowed?(s, e, keys) do
    not active?(s, e) or
      Enum.all?(keys, fn key ->
        not Map.has_key?(s.types[e["type"]].delegated, key)
      end)
  end

  def handoff(types, members) do
    for {id, e} <- members,
        keys = Map.keys(types[e["type"]].delegated),
        keys != [],
        into: %{},
        do: {id, Map.take(e["fields"], keys)}
  end

  def checkpoint?(s, ids, values) when is_map(values) do
    # Exact entity and field sets prevent partial or unauthorized group writes.
    expected =
      for id <- ids,
          schema = s.types[s.d.entities[id]["type"]].delegated,
          map_size(schema) > 0,
          do: {id, schema}

    length(expected) == map_size(values) and
      Enum.all?(expected, fn {id, schema} -> typed?(values[id], schema) end)
  end

  def checkpoint?(_, _, _), do: false
end
