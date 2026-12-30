defmodule ActorSync.Compatibility do
  @moduledoc false

  # Both contracts come from the trusted host registry. The peer selects a
  # version, never an allowlist of properties or writers.
  def select(current, _old, version) when version === current.version, do: {:ok, current}

  def select(current, %{version: v} = old, v)
      when is_integer(v) and v >= 0 and v < current.version do
    same_behavior =
      Map.drop(current, [:contract, :fields, :version]) ===
        Map.drop(old, [:contract, :fields, :version])

    retained = Map.take(current.contract, Map.keys(old.contract)) === old.contract

    # An unchanged delegated map also excludes new delegated fields.
    if same_behavior and retained and map_size(current.contract) > map_size(old.contract),
      do: {:ok, old},
      else: :error
  end

  def select(_, _, _), do: :error

  def negotiate(types, compatible, versions) do
    Map.new(types, fn {name, current} ->
      version = versions[name]

      case select(current, compatible[name], version) do
        {:ok, contract} ->
          {name, contract}

        :error ->
          throw({:reject, {:schema, name, current.version, if(is_integer(version), do: version)}})
      end
    end)
  end

  def project(view, e) do
    type = Map.fetch!(view, e["type"])

    if type.version == e["schema"] do
      e
    else
      %{e | "schema" => type.version, "fields" => Map.take(e["fields"], Map.keys(type.fields))}
    end
  end
end
