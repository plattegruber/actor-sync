defmodule ActorSync.Preflight do
  @moduledoc """
  Compare two trusted host type registries with an offline Unreal export.
  Optional snapshot is an adapter load result. Reports contain metadata and
  counts only. No adapter, listener or application callback is invoked here.
  """
  alias ActorSync.{Compatibility, Fields, Motion, World}

  def check(%{released: released, candidate: candidate, game: game} = input) do
    old = Fields.prepare(released)
    new = Fields.prepare(candidate)
    compatible = Fields.prepare(Map.get(input, :compatible_types, %{}))
    %{"versions" => versions, "types" => types} = game
    snapshot = Map.get(input, :snapshot)

    rows =
      if snapshot do
        entities = World.resolve_groups(snapshot.entities)

        Enum.group_by(entities, fn {_, e} -> e["type"] end, fn {id, e} ->
          {e, World.shape_error(entities, id, e)}
        end)
      end

    names = Enum.uniq(Map.keys(old) ++ Map.keys(new) ++ Map.keys(versions) ++ Map.keys(types))

    findings =
      Enum.flat_map(names, fn name ->
        records = if rows, do: Map.get(rows, name, [])
        current = new[name]
        version = versions[name]

        (differences(old[name], current) ++
           game_check(current, compatible[name], version, types[name]) ++
           store_check(records, current))
        |> Enum.map(fn finding ->
          Map.merge(finding, %{
            type: name,
            released: version_of(old[name]),
            candidate: version_of(current),
            client: version,
            entities: if(records, do: length(records))
          })
        end)
      end)

    unknown =
      if rows,
        do: rows |> Map.drop(names) |> Map.values() |> Enum.map(&length/1) |> Enum.sum(),
        else: 0

    findings =
      if unknown > 0 do
        [
          Map.merge(issue(:migration, :unknown_stored_type), %{
            type: "*",
            entities: unknown,
            affected: unknown
          })
          | findings
        ]
      else
        findings
      end

    %{
      ok: Enum.all?(findings, &(&1.category == :info)),
      findings: Enum.sort_by(findings, &{&1.type, &1.field, &1.category, &1.reason})
    }
  end

  defp issue(category, reason, field \\ "*"),
    do: %{category: category, reason: reason, field: field}

  defp version_of(nil), do: nil
  defp version_of(schema), do: schema.version
  defp keys(a, b), do: Enum.uniq(Map.keys(a) ++ Map.keys(b))

  defp differences(nil, nil), do: []
  defp differences(nil, _), do: [issue(:info, :new_type)]
  defp differences(_, nil), do: [issue(:review, :removed_type)]

  defp differences(old, new) do
    fields =
      Enum.flat_map(keys(old.contract, new.contract), fn field ->
        case {old.contract[field], new.contract[field]} do
          {nil, _} ->
            [issue(:info, :added_field, field)]

          {_, nil} ->
            [issue(:review, :removed_field, field)]

          {a, b} ->
            for key <- [:type, :writer], a[key] != b[key] do
              issue(:review, if(key == :type, do: :changed_type, else: :changed_writer), field)
            end
        end
      end)

    semantics =
      for field <- keys(Map.get(old, :semantics, %{}), Map.get(new, :semantics, %{})),
          old[:semantics][field] != new[:semantics][field],
          do: issue(:review, :changed_semantics, field)

    behavior =
      for key <- [:binding, :commands, :events],
          old[key] != new[key],
          do: issue(:review, :changed_contract, Atom.to_string(key))

    changes = fields ++ semantics ++ behavior

    cond do
      old.version > new.version -> [issue(:review, :downgrade) | changes]
      old.version < new.version -> [issue(:info, :version_change) | changes]
      changes != [] -> [issue(:review, :unchanged_version) | changes]
      true -> []
    end
  end

  defp game_check(nil, _, _, _), do: [issue(:review, :unused_client_type)]

  defp game_check(current, previous, version, game) do
    {schema, errors} =
      case Compatibility.select(current, previous, version) do
        {:ok, schema} -> {schema, []}
        :error -> {current, [issue(:client, :schema_version)]}
      end

    case game do
      %{"bindings" => bindings} when is_list(bindings) ->
        errors ++ binding_check(schema, bindings) ++ action_check(schema, game)

      _ ->
        [issue(:client, :missing_class_or_component) | errors]
    end
  end

  defp action_check(schema, game) do
    for key <- [:events, :commands],
        name <- Map.keys(Map.get(schema, key, %{})),
        name not in Map.get(game, Atom.to_string(key), []),
        do: issue(:client, if(key == :events, do: :missing_event, else: :missing_command), name)
  end

  defp binding_check(schema, bindings) do
    counts = Enum.frequencies_by(bindings, & &1["field"])
    targets = Enum.frequencies_by(bindings, &String.downcase(&1["property"] || ""))

    missing =
      for field <- Map.keys(schema.contract),
          not Map.has_key?(counts, field),
          do: issue(:client, :missing_binding, field)

    missing ++
      Enum.flat_map(bindings, fn b ->
        field = b["field"]
        target = String.downcase(b["property"] || "")
        rule = schema.contract[field]
        expected = if rule && rule.type == :entity_id, do: "string", else: to_string(rule[:type])

        for {reason, true} <- [
              unknown_field: is_nil(rule),
              duplicate_binding: counts[field] > 1,
              duplicate_target: targets[target] > 1,
              missing_target: target == "" or b["type"] in [nil, "missing"],
              property_type: rule != nil and b["type"] not in [nil, "missing", expected],
              writer: rule != nil and b["writer"] != to_string(rule.writer)
            ],
            do: Map.put(issue(:client, reason, field), :property, b["property"])
      end)
  end

  defp store_check(nil, _), do: []
  defp store_check([], _), do: []

  defp store_check(rows, nil),
    do: [Map.put(issue(:migration, :removed_type), :affected, length(rows))]

  defp store_check(rows, schema) do
    rows
    |> Enum.flat_map(fn {row, shape} ->
      structure = if shape, do: [issue(:migration, shape)], else: []
      fields = row["fields"]

      errors =
        for {name, type} <- schema.fields,
            not is_map(fields) or not Motion.typed?(Map.take(fields, [name]), %{name => type}),
            do:
              issue(
                :migration,
                if(is_map(fields) and Map.has_key?(fields, name),
                  do: :invalid_value,
                  else: :missing_field
                ),
                name
              )

      extras = if is_map(fields), do: Map.keys(fields) -- Map.keys(schema.fields), else: []
      extra = for field <- extras, do: issue(:migration, :extra_field, field)

      version =
        if row["schema"] !== schema.version, do: [issue(:migration, :stored_version)], else: []

      invalid = if not is_map(fields), do: [issue(:migration, :invalid_fields)], else: []
      structure ++ version ++ invalid ++ errors ++ extra
    end)
    |> Enum.frequencies()
    |> Enum.map(fn {finding, count} -> Map.put(finding, :affected, count) end)
  end

  def text(%{findings: []}), do: "Compatible"

  def text(report) do
    Enum.map_join(report.findings, "\n", fn f ->
      count =
        cond do
          f[:affected] -> " affected=#{f.affected}"
          f[:entities] -> " entities=#{f.entities}"
          true -> ""
        end

      property = if f[:property], do: " property=#{f.property}", else: ""

      "#{f.category} #{f.type}.#{f.field} #{f.reason} released=#{f[:released]} candidate=#{f[:candidate]} client=#{f[:client]}" <>
        property <> count
    end)
  end
end
