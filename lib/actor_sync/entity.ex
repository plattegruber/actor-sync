defmodule ActorSync.Entity do
  @moduledoc """
  An opt-in struct and named field API for a single ActorSync type.

  Declare each field once with an explicit authority. Use :wire to keep a
  stable wire name across a local rename. A missing default means required.
  Defaults apply to new structs only. Existing stored data needs migration.

  create/3 inserts once. Pass motion: (optionally group: and grounded:) for
  a body or parent_id: for a mounted child. fetch/2 returns a field snapshot.
  put_fields/3 patches only the named fields. The world checks live authority.
  """

  alias ActorSync.{Fields, Motion}

  defmacro entity(type, opts, do: block) do
    # Emit the struct right here so subsequent functions in the same module
    # can construct it and pattern-match on %__MODULE__{}.
    lines =
      case block do
        {:__block__, _, entries} -> entries
        entry -> [entry]
      end

    declarations =
      for line <- lines do
        case line do
          {:synced, _, [name, kind, options]} ->
            quote do: {unquote(name), unquote(kind), unquote(options)}

          _ ->
            raise ArgumentError, "expected synced :name, :kind, authority: ... in entity"
        end
      end

    quote do
      @sync_spec ActorSync.Entity.compile_schema(
                   unquote(type),
                   unquote(opts),
                   unquote(declarations)
                 )
      @enforce_keys [:id | @sync_spec.required]
      defstruct [:id | @sync_spec.defaults]

      @doc "The persistent type key used in the world registry."
      def type_key, do: @sync_spec.type
      @doc "The ordinary ActorSync type registration, without struct defaults."
      def schema, do: @sync_spec.schema
      @doc false
      def __sync_keys__, do: @sync_spec.keys
      @doc false
      def __sync_contract__, do: @sync_spec.contract

      @doc "Insert a new body or mounted child once. Existing IDs are never overwritten."
      def create(world, %__MODULE__{} = value, placement),
        do: ActorSync.Entity.create(world, value, placement)

      def create(_, _, _), do: {:error, :identity}

      @doc "Return {:ok, snapshot} for one entity, including current host fallback state."
      def fetch(world, id), do: ActorSync.Entity.fetch(world, __MODULE__, id)

      @doc "Patch named local fields atomically using a keyword list or atom-keyed map."
      def put_fields(world, id, changes),
        do: ActorSync.Entity.patch(world, __MODULE__, id, changes)
    end
  end

  @doc false
  def compile_schema(type, opts, rows) do
    validate_options!(opts, [:version, :binding, :commands, :events, :semantics])
    version = opts[:version]
    binding = opts[:binding]

    unless Motion.id?(type) and Motion.integer?(version) and
             binding in [:spawn_if_missing, :placed_only] do
      raise ArgumentError, "invalid entity type, version or binding"
    end

    declarations =
      Enum.map(rows, fn {key, kind, options} ->
        validate_options!(options, [:authority, :wire, :default])

        unless is_atom(key) and key not in [:id, :__struct__, nil, false, true] do
          raise ArgumentError, "invalid or reserved field #{inspect(key)}"
        end

        wire = Keyword.get(options, :wire, Atom.to_string(key))

        unless Motion.id?(wire) and Keyword.has_key?(options, :authority) do
          raise ArgumentError, "#{type}.#{key} requires a wire name and explicit authority"
        end

        {wire, kind, options[:authority]}
      end)

    schema = %{
      version: version,
      binding: binding,
      fields: declarations,
      commands: actions!(opts, :commands),
      events: actions!(opts, :events)
    }

    schema =
      case Keyword.fetch(opts, :semantics) do
        :error -> schema
        {:ok, semantics} when is_map(semantics) -> Map.put(schema, :semantics, semantics)
        _ -> raise ArgumentError, "expected a semantics map"
      end

    # Reuse the wire contract validator, including writer and duplicate checks.
    prepared = Fields.prepare(%{type => schema})

    keys =
      Map.new(Enum.zip(rows, declarations), fn {{key, _, _}, {wire, _, _}} -> {key, wire} end)

    if map_size(keys) != length(rows),
      do: raise(ArgumentError, "duplicate local field on #{type}")

    defaults =
      for {key, kind, options} <- rows do
        default = options[:default]

        if Keyword.has_key?(options, :default) and
             not Motion.typed?(%{keys[key] => default}, %{keys[key] => kind}) do
          raise ArgumentError, "invalid default for #{type}.#{key}"
        end

        {key, default}
      end

    required = for {key, _, options} <- rows, not Keyword.has_key?(options, :default), do: key

    %{
      type: type,
      schema: schema,
      keys: keys,
      defaults: defaults,
      required: required,
      contract: {type, Fields.signature(prepared[type])}
    }
  end

  defp actions!(opts, key) do
    actions = Keyword.get(opts, key, %{})

    unless is_map(actions) and
             Enum.all?(actions, fn {name, args} ->
               Motion.id?(name) and is_map(args) and
                 Enum.all?(args, fn {arg, kind} -> Motion.id?(arg) and Fields.kind?(kind) end)
             end),
           do: raise(ArgumentError, "invalid #{key} declaration")

    actions
  end

  defp validate_options!(opts, allowed) do
    unless Keyword.keyword?(opts) and Keyword.keys(opts) -- allowed == [] do
      raise ArgumentError, "unknown or duplicate ActorSync option in #{inspect(opts)}"
    end
  end

  @doc "Build the host type registry, rejecting duplicate persistent type keys."
  def types(modules) do
    Enum.reduce(modules, %{}, fn mod, acc ->
      key = mod.type_key()
      if Map.has_key?(acc, key), do: raise(ArgumentError, "duplicate registered type #{key}")
      Map.put(acc, key, mod.schema())
    end)
  end

  @doc false
  def create(world, %module{id: id} = value, opts) do
    with {:ok, placement} <- placement(opts) do
      fields = Map.new(module.__sync_keys__(), fn {k, wire} -> {wire, Map.fetch!(value, k)} end)
      call(world, module, id, {:insert, Map.put(placement, "fields", fields)})
    end
  end

  defp placement(parent_id: id) when is_binary(id), do: {:ok, %{"parent_id" => id}}

  defp placement(opts) do
    if Keyword.keyword?(opts) and Keyword.keys(opts) -- [:motion, :group, :grounded] == [] and
         is_map(opts[:motion]) and is_boolean(Keyword.get(opts, :grounded, false)) do
      {:ok, Map.new(opts, fn {k, v} -> {Atom.to_string(k), v} end)}
    else
      {:error, :placement}
    end
  end

  @doc false
  def fetch(world, module, id) do
    with {:ok, fields} <- call(world, module, id, :fetch) do
      values = for {k, wire} <- module.__sync_keys__(), do: {k, Map.fetch!(fields, wire)}
      {:ok, struct!(module, [{:id, id} | values])}
    end
  end

  @doc false
  def patch(world, module, id, changes) do
    keys = module.__sync_keys__()

    if (is_map(changes) and not is_struct(changes)) or Keyword.keyword?(changes) do
      patch = Map.new(changes, fn {k, value} -> {keys[k], value} end)

      cond do
        map_size(patch) == 0 -> {:error, :values}
        Map.has_key?(patch, nil) -> {:error, :unknown_field}
        map_size(patch) != Enum.count(changes) -> {:error, :duplicate_field}
        true -> call(world, module, id, {:patch, patch})
      end
    else
      {:error, :values}
    end
  end

  defp call(world, module, id, operation) do
    GenServer.call(world, {:entity, module.__sync_contract__(), id, operation})
  end
end
