defmodule ActorSync.Migration do
  @moduledoc """
  Offline, forward-only upgrades. Each {type, version} key advances one
  version. Supply {:defaults, map} or a pure function of (id, fields)
  returning {:ok, fields} or :error. Only fields and schema may change.
  The host must fence all other writers across load, validation and save.
  """

  def run(opts, steps, mode) when mode in [:dry_run, :commit] and is_map(steps) do
    o = Map.new(opts)

    if mode == :commit and GenServer.whereis(o.name) != nil do
      {:error, :world_running}
    else
      data = o.host.load(o.store)

      with :ok <- drained(data),
           {:ok, next, count} <- upgrade(data, o.types, steps),
           {:ok, _} <- ActorSync.World.prepare(o, next) do
        # Discard runtime defaults and clock calculations from validation.
        # Only the explicitly migrated records belong in this transaction.
        if mode == :commit and count > 0, do: :ok = o.host.save(o.store, next)
        {:ok, %{mode: mode, changed: count}}
      end
    end
  end

  defp drained(data) do
    if Map.get(data, :grants, %{}) == %{}, do: :ok, else: {:error, :outstanding_grants}
  end

  defp upgrade(data, types, steps) do
    {entities, errors, count} =
      Enum.reduce(data.entities, {data.entities, [], 0}, fn {id, e}, {rows, errors, n} ->
        case convert(id, e, types[e["type"]], steps) do
          {:ok, ^e} -> {rows, errors, n}
          {:ok, row} -> {Map.put(rows, id, row), errors, n + 1}
          {:error, reason} -> {rows, [{id, reason} | errors], n}
        end
      end)

    if errors == [],
      do: {:ok, %{data | entities: entities}, count},
      else: {:error, {:migration, Enum.sort(errors)}}
  end

  defp convert(_, _, nil, _), do: {:error, :unknown_type}

  defp convert(id, %{"schema" => v, "fields" => fields} = e, %{version: target} = type, steps)
       when is_integer(v) and v >= 0 and is_map(fields) do
    cond do
      v > target ->
        {:error, :downgrade}

      v == target ->
        {:ok, e}

      true ->
        case step(steps[{e["type"], v}], id, fields) do
          {:ok, updated} when is_map(updated) ->
            row = %{e | "schema" => v + 1, "fields" => updated}
            convert(id, row, type, steps)

          :missing ->
            {:error, {:missing_step, v}}

          _ ->
            {:error, {:failed_step, v}}
        end
    end
  end

  defp convert(_, _, _, _), do: {:error, :invalid_record}

  defp step(nil, _, _), do: :missing

  defp step({:defaults, defaults}, _, fields) when is_map(defaults),
    do: {:ok, Map.merge(defaults, fields)}

  defp step(fun, id, fields) when is_function(fun, 2) do
    case fun.(id, fields) do
      {:ok, updated} -> {:ok, updated}
      _ -> :error
    end
  catch
    _, _ -> :error
  end

  defp step(_, _, _), do: :error
end
