defmodule ActorSync.World do
  use GenServer
  import ActorSync.Motion
  alias ActorSync.{Compatibility, Fields, Listener}
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])
  defp uid, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
  # Keep a fixed origin across restarts. Re-anchoring at every save would
  # introduce rounding drift at fractional rates.
  defp at(origin, wall_ms),
    do: origin.simulation_ms + round((wall_ms - origin.wall_ms) * origin.rate)

  defp now(s), do: at(s.d.simulation_clock, s.clock.())

  defp simulation_clock(s, d) do
    case Map.fetch(d, :simulation_clock) do
      :error ->
        wall = s.clock.()
        {:ok, %{wall_ms: wall, simulation_ms: wall, rate: s.rate}}

      {:ok, %{wall_ms: wall, simulation_ms: sim, rate: previous} = origin}
      when is_integer(wall) and is_integer(sim) and is_number(previous) and previous >= 0 ->
        cond do
          previous == s.rate ->
            {:ok, origin}

          Map.get(s, :rate_change) == :continue ->
            now_wall = s.clock.()
            {:ok, %{wall_ms: now_wall, simulation_ms: at(origin, now_wall), rate: s.rate}}

          true ->
            {:error,
             {:rate_mismatch,
              [
                stored: previous,
                requested: s.rate,
                hint: "set rate_change: :continue to change rate at startup"
              ]}}
        end

      _ ->
        {:error, :invalid_simulation_clock}
    end
  end

  defp mono(s), do: s.mono.()
  defp check(true, _), do: :ok
  defp check(_, reason), do: throw({:reject, reason})

  def format_status(status),
    do: Map.drop(status, [:message, :state, :log]) |> Map.put(:state, :redacted)

  # Correlation and session metadata can change during replay. The action cannot.
  defp fingerprint(m, keys) do
    data = Map.take(m, keys)
    :crypto.hash(:sha256, :erlang.term_to_binary(data, [:deterministic]))
  end

  defp save(s, d) do
    :ok = s.host.save(s.store, d)
    %{s | d: d}
  end

  def init(opts) do
    # Reserve the endpoint before touching durable state. A duplicate launch
    # must never invalidate the live instance's grants during its startup.
    case ActorSync.Listener.listen(Keyword.fetch!(opts, :port)) do
      {:ok, listener} ->
        Process.flag(:trap_exit, true)

        case load_world(Map.put(Map.new(opts), :listener, listener)) do
          {:stop, _} = error ->
            :gen_tcp.close(listener)
            error

          started ->
            started
        end

      {:error, reason} ->
        {:stop, reason}
    end
  end

  # Close synchronously on a planned restart so the replacement can bind
  # the same endpoint as soon as the supervisor has stopped.
  def terminate(_reason, s), do: :gen_tcp.close(s.listener)

  defp load_world(o) do
    case prepare(o, o.host.load(o.store)) do
      {:ok, s} ->
        Process.send_after(self(), :tick, 50)
        {:ok, recover(save(s, s.d), :restart)}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  # Shared startup and offline validation. Never bind, save, recover or schedule here.
  @doc false
  def prepare(o, data) do
    types = Fields.prepare(o.types)
    compatible = Fields.prepare(Map.get(o, :compatible_types, %{}))
    signatures = Map.new(types, fn {name, schema} -> {name, Fields.signature(schema)} end)

    o =
      Map.merge(o, %{
        types: types,
        view: types,
        compatible_types: compatible,
        signatures: signatures
      })

    d =
      Map.merge(
        %{
          rev: 0,
          grants: %{},
          deleted: %{},
          reports: %{},
          commands: %{},
          released: %{},
          created: %{}
        },
        data
      )

    s =
      Map.merge(
        %{
          lease: 5000,
          interest: fn _ -> true end,
          poses: false,
          attached_fields: false,
          next_pose: 0,
          last_age: nil,
          coalesced: 0,
          heartbeat: 1000,
          interval: 100,
          rate: 1,
          clock: fn -> System.system_time(:millisecond) end,
          mono: fn -> System.monotonic_time(:millisecond) end,
          peer: nil,
          session: "",
          ready: false,
          until: 0,
          waiters: %{},
          rejections: 0,
          resyncs: 0,
          connections: 0,
          observe: fn _, _ -> :ok end
        },
        o
      )

    # Adapters can also seed a world directly from load/1.
    d = %{d | entities: resolve_groups(d.entities)}

    for {id, e} <- d.entities do
      if error = shape_error(d.entities, id, e), do: throw({:invalid_store, id, error})

      schema = s.types[e["type"]]

      unless schema && schema.version === e["schema"] && typed?(e["fields"], schema.fields) do
        throw({:invalid_store, id, :schema_or_fields})
      end
    end

    unless id?(s.world) and Map.get(d, :world, s.world) == s.world,
      do: throw({:invalid_store, nil, :world})

    true = is_number(s.rate) and s.rate >= 0
    d = Map.put(d, :world, s.world)

    true =
      s.heartbeat > 0 and s.lease >= 3 * s.heartbeat and s.interval > 0 and s.interval < s.lease

    s = Map.put(s, :max_groups, Listener.max_groups(s.interval, s.heartbeat))
    # Fail before the first save or grant recovery, even for an empty world.
    bytes = max_welcome_bytes(s)
    limit = Listener.max_line()

    if bytes > limit do
      {:error,
       {:welcome_too_large,
        [bytes: bytes, limit: limit, hint: "reduce registered types or field names"]}}
    else
      with {:ok, origin} <- simulation_clock(s, d) do
        {:ok, Map.put(s, :d, Map.put(d, :simulation_clock, origin))}
      end
    end
  catch
    {:invalid_store, _, _} = error -> {:error, error}
  end

  @doc false
  def resolve_groups(entities) do
    Map.new(entities, fn {id, e} -> {id, resolve_group(entities, e)} end)
  end

  @doc false
  def shape_error(entities, id, e) do
    cond do
      not (id?(id) and id == e["entity_id"] and id?(e["group"])) -> :identity_or_group
      child?(e) and not valid_child?(entities, e) -> :invalid_parent
      not child?(e) and not valid?(e["motion"]) -> :motion
      true -> nil
    end
  end

  defp child?(e), do: Map.has_key?(e, "parent_id")

  defp resolve_group(_entities, %{"group" => _} = e), do: e

  defp resolve_group(entities, e) do
    # Look up the parent directly so load order and reparenting don't matter.
    id = if child?(e), do: e["parent_id"], else: e["entity_id"]
    Map.put(e, "group", Map.get(Map.get(entities, id, %{}), "group", id))
  end

  defp valid_child?(entities, e) do
    parent = entities[e["parent_id"]]

    id?(e["parent_id"]) and parent != nil and not child?(parent) and
      parent["group"] == e["group"] and not Map.has_key?(e, "motion") and
      not Map.has_key?(e, "grounded")
  end

  defp advance(_s, %{"parent_id" => _} = child, _t, _reason), do: child
  defp advance(s, body, t, reason), do: s.host.advance(body, t, reason)

  defp recover(s, reason) do
    if map_size(s.d.grants) == 0 do
      s
    else
      t = now(s)

      entities =
        Enum.reduce(s.d.grants, s.d.entities, fn {_, g}, acc ->
          Enum.reduce(g.ids, acc, fn id, a ->
            Map.update!(a, id, &advance(s, &1, t, reason))
          end)
        end)

      s.observe.(:fallback, reason)
      save(s, %{s.d | entities: entities, grants: %{}})
    end
  end

  defp end_session(s) do
    for {id, {pid, _}} <- s.waiters, do: send(pid, {:command, id, :unknown})
    %{s | peer: nil, ready: false, waiters: %{}, session: "", view: s.types}
  end

  defp expire(s) do
    s =
      Enum.reduce(s.waiters, s, fn {id, {pid, deadline}}, acc ->
        if deadline <= now(s) do
          send(pid, {:command, id, :unknown})
          %{acc | waiters: Map.delete(acc.waiters, id)}
        else
          acc
        end
      end)

    expired = Enum.any?(s.d.grants, fn {_, g} -> mono(s) >= g.sample_due end)

    if expired or ((s.peer != nil or map_size(s.d.grants) > 0) and mono(s) >= s.until) do
      if s.peer, do: send(s.peer, :close)
      recover(end_session(s), :expired)
    else
      s
    end
  end

  def handle_info(:tick, s) do
    Process.send_after(self(), :tick, 50)
    {:noreply, s |> expire() |> poses()}
  end

  def handle_info({:DOWN, _, :process, pid, _}, %{peer: pid} = s),
    do: {:noreply, end_session(s)}

  def handle_info(_, s), do: {:noreply, s}

  defp envelope(s, kind, data),
    do:
      Map.merge(
        %{"v" => 1, "world" => s.world, "session" => s.session, "kind" => kind, "id" => uid()},
        data
      )

  defp push(s, kind, data), do: write(s.peer, envelope(s, kind, data))
  defp write(nil, _), do: :ok

  defp write(pid, msg) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, n} when n < 256 ->
        send(pid, {:write, [JSON.encode_to_iodata!(msg), "\n"]})

      _ ->
        Process.exit(pid, :kill)
    end
  end

  defp current(s, e, t),
    do: if(Map.has_key?(s.d.grants, e["group"]), do: e, else: advance(s, e, t, :read))

  defp visible(s, e), do: e != nil and (Map.has_key?(s.d.grants, e["group"]) or s.interest.(e))

  defp poses(s) do
    if s.poses and s.ready == true and mono(s) >= s.next_pose do
      t = now(s)
      s = %{s | next_pose: mono(s) + s.interval}

      bodies =
        for {id, e} <- s.d.entities,
            not child?(e),
            is_nil(s.d.grants[e["group"]]),
            visible(s, e),
            do: {id, current(s, e, t)["motion"]}

      Enum.reduce(Enum.chunk_every(bodies, 64), s, fn batch, a ->
        case Process.info(a.peer, :message_queue_len) do
          {:message_queue_len, n} when n < 32 ->
            push(a, "poses", %{"bodies" => Map.new(batch), "rev" => a.d.rev})
            a

          _ ->
            %{a | coalesced: a.coalesced + length(batch)}
        end
      end)
    else
      s
    end
  end

  defp wire_entity(s, e, t), do: Compatibility.project(s.view, current(s, e, t))

  defp snapshot(s) do
    t = now(s)
    tag = uid()
    rows = for {_, e} <- s.d.entities, visible(s, e), do: wire_entity(s, e, t)
    push(s, "begin", %{"rev" => s.d.rev, "count" => length(rows)})

    send(
      s.peer,
      {:snapshot, envelope(s, "item", %{}), rows}
    )

    push(s, "end", %{"rev" => s.d.rev, "id" => tag})
    # A second snapshot can overtake the first acknowledgement. Only the
    # latest end tag opens the barrier. Bound pending tags like the send queue.
    pending = if is_list(s.ready), do: Enum.take(s.ready, 255), else: []
    %{s | ready: [tag | pending]}
  end

  defp versions(s), do: Map.new(s.view, fn {k, v} -> {k, v.version} end)

  defp welcome(s, ref, at) do
    envelope(s, "welcome", %{
      "ref" => ref,
      "lease" => s.lease,
      "heartbeat" => s.heartbeat,
      "interval" => s.interval,
      "at" => at,
      "schemas" => versions(s),
      "field_bindings" => Fields.manifest(s.view),
      "max_line" => Listener.max_line(),
      "max_groups" => s.max_groups,
      "poses" => s.poses
    })
  end

  defp max_welcome_bytes(s) do
    # An opaque 128-byte hello ID may require six JSON bytes per byte.
    # Reserve the widest protocol timestamp and boolean and include the LF.
    ref = :binary.copy(<<0>>, 128)
    packet = welcome(%{s | session: uid(), poses: false}, ref, 9_007_199_254_740_991)
    IO.iodata_length([JSON.encode_to_iodata!(packet), "\n"])
  end

  def handle_call(:listener, _, s), do: {:reply, s.listener, s}

  def handle_call({:outcome, id}, _, s), do: {:reply, Map.fetch(s.d.commands, id), s}

  def handle_call(:status, _, state) do
    s = expire(state)
    t = now(s)
    entities = Map.new(s.d.entities, fn {id, e} -> {id, current(s, e, t)} end)

    owners =
      Map.new(entities, fn {id, e} ->
        owner =
          cond do
            child?(e) -> :attached
            s.d.grants[e["group"]] -> :physics
            true -> :host
          end

        {id, owner}
      end)

    {:reply,
     %{
       world: s.world,
       at: t,
       session: s.session,
       version: 1,
       connected: s.peer != nil,
       ready: s.ready == true,
       rev: s.d.rev,
       entities: entities,
       owners: owners,
       max_groups: s.max_groups,
       active_groups: map_size(s.d.grants),
       field_owners: Map.new(entities, fn {id, e} -> {id, Fields.owners(s, e)} end),
       rejections: s.rejections,
       resyncs: s.resyncs,
       connections: s.connections,
       pending: map_size(s.waiters),
       last_sample_age_ms: s.last_age,
       coalesced: s.coalesced,
       queue: if(s.peer, do: Process.info(s.peer, :message_queue_len), else: nil)
     }, s}
  end

  def handle_call({:wire, m}, {pid, _}, state) do
    s = expire(state)

    try do
      check(m["v"] === 1, :version)
      check(m["world"] == s.world, :world)
      check(id?(m["id"]), :message_id)

      next =
        if m["kind"] == "hello" do
          check(
            m["key"] == s.key and m["role"] == "physics" and m["session"] == "",
            :authentication
          )

          check(is_map(m["schemas"]), :schema)
          view = Compatibility.negotiate(s.types, s.compatible_types, m["schemas"])

          check(
            m["field_bindings"] === 1 or
              Enum.all?(s.types, fn {_, schema} -> map_size(schema.delegated) == 0 end),
            :field_bindings_required
          )

          check(
            m["attached_fields"] === 1 or not Enum.any?(s.d.entities, fn {_, e} -> child?(e) end),
            :attached_fields_required
          )

          check(s.peer == nil and map_size(s.d.grants) == 0, :busy)
          Process.monitor(pid)

          a = %{
            s
            | peer: pid,
              view: view,
              session: uid(),
              until: mono(s) + s.lease,
              connections: s.connections + 1,
              poses: m["poses"] == true,
              attached_fields: m["attached_fields"] === 1,
              next_pose: mono(s)
          }

          write(pid, welcome(a, m["id"], now(s)))
          snapshot(a)
        else
          check(pid == s.peer and m["session"] == s.session, :session)
          receive_message(s, m, m["kind"])
        end

      {:reply, :ok, next}
    catch
      {:reject, reason} ->
        ref = if id?(m["id"]), do: m["id"], else: ""

        {reason, details} =
          case reason do
            {:schema, name, host, client} ->
              {:schema, %{"type" => name, "host_version" => host, "client_version" => client}}

            _ ->
              {reason, %{}}
          end

        error = Map.merge(details, %{"ref" => ref, "reason" => to_string(reason)})

        error =
          if reason == :capacity do
            Map.merge(error, %{
              "max_groups" => s.max_groups,
              "interval" => s.interval,
              "group" => m["group"]
            })
          else
            error
          end

        write(pid, envelope(if(pid == s.peer, do: s, else: %{s | session: ""}), "error", error))

        s.observe.(:reject, reason)
        {:reply, :ok, %{s | rejections: s.rejections + 1}}
    end
  end

  # A typed read, insert or patch is a single world operation. Never read the
  # full status map or race a pre-check against a grant or a competing insert.
  def handle_call({:entity, {type, signature}, id, op}, _, state) do
    s = expire(state)
    entity = s.d.entities[id]

    try do
      check(id?(id), :entity)
      check(Map.fetch(s.signatures, type) == {:ok, signature}, :schema)
      check(is_nil(entity) or entity["type"] == type, :identity)

      case op do
        {:insert, attrs} ->
          check(is_nil(entity), :already_exists)
          row = Map.merge(attrs, %{"type" => type, "entity_id" => id})
          {:reply, :ok, local(s, {:put, row})}

        :fetch ->
          check(entity != nil, :entity)
          {:reply, {:ok, current(s, entity, now(s))["fields"]}, s}

        {:patch, patch} ->
          {:reply, :ok, local(s, {:put_fields, id, patch})}
      end
    catch
      {:reject, reason} -> {:reply, {:error, reason}, s}
    end
  end

  def handle_call(op, _, state) do
    s = expire(state)

    try do
      {:reply, :ok, local(s, op)}
    catch
      {:reject, r} -> {:reply, {:error, r}, s}
    end
  end

  defp local(s, {:put_fields, id, patch}) do
    e = s.d.entities[id]
    check(e != nil, :entity)
    check(is_map(patch) and map_size(patch) > 0, :values)
    check(Fields.allowed?(s, e, Map.keys(patch)), :field_authority)
    fields = Map.merge(e["fields"], patch)
    if fields === e["fields"], do: s, else: local(s, {:put, %{e | "fields" => fields}})
  end

  defp local(s, {:reparent, id, parent_id}) do
    child = s.d.entities[id]
    check(child != nil and child?(child), :entity)
    local(s, {:put, child |> Map.delete("group") |> Map.put("parent_id", parent_id)})
  end

  defp local(s, {:regroup, id, group}) do
    body = s.d.entities[id]
    check(body != nil and not child?(body), :entity)
    check(id?(group), :group)
    check(is_nil(s.d.grants[body["group"]]) and is_nil(s.d.grants[group]), :busy)

    if body["group"] == group do
      s
    else
      rev = s.d.rev + 1
      at = max(now(s), body["motion"]["at"])

      # Advance under the old membership, then publish the body and every
      # mounted child in one commit. No peer may observe a split family.
      entities =
        Enum.reduce(s.d.entities, s.d.entities, fn {key, e}, acc ->
          if key == id or e["parent_id"] == id do
            row = advance(s, e, at, :read) |> Map.merge(%{"group" => group, "rev" => rev})
            check(byte_size(JSON.encode!(row)) < 64000, :oversize)
            Map.put(acc, key, row)
          else
            acc
          end
        end)

      a = save(s, %{s.d | rev: rev, entities: entities})
      if a.peer, do: snapshot(a), else: a
    end
  end

  defp local(s, {:put, e}) do
    id = e["entity_id"]
    type = s.types[e["type"]]
    old = s.d.entities[id]
    check(id?(id) and type != nil and is_nil(s.d.deleted[id]), :entity)
    check(old == nil or (old["type"] == e["type"] and child?(old) == child?(e)), :identity)
    check(typed?(e["fields"], type.fields), :values)
    e = resolve_group(s.d.entities, e)

    if child?(e) do
      check(s.peer == nil or s.attached_fields, :attached_fields_required)
      check(valid_child?(s.d.entities, e), :invalid_parent)

      if old && old["parent_id"] != e["parent_id"] do
        check(is_nil(s.d.grants[old["group"]]) and is_nil(s.d.grants[e["group"]]), :busy)
      end
    else
      check(id?(e["group"]), :entity)
      check(valid?(e["motion"]), :values)
      check(old == nil or old["group"] == e["group"], :identity)
    end

    check(old != nil or is_nil(s.d.grants[e["group"]]), :busy)

    if old do
      changed = for {k, v} <- e["fields"], old["fields"][k] !== v, do: k
      check(Fields.allowed?(s, old, changed), :field_authority)
    end

    check(is_nil(s.d.grants[e["group"]]) or e["grounded"] != true, :handoff_required)

    if old && !child?(e) && !s.d.grants[e["group"]] do
      check(e["motion"]["at"] >= old["motion"]["at"], :stale_motion)
    end

    check(byte_size(JSON.encode!(e)) < 64000, :oversize)
    r = s.d.rev + 1

    e =
      Map.merge(e, %{"schema" => type.version, "binding" => to_string(type.binding), "rev" => r})

    e = if !child?(e) && s.d.grants[e["group"]], do: Map.put(e, "motion", old["motion"]), else: e
    a = save(s, %{s.d | rev: r, entities: Map.put(s.d.entities, id, e)})

    cond do
      visible(a, e) -> push(a, "put", %{"rev" => r, "entity" => wire_entity(a, e, now(a))})
      visible(s, old) -> push(a, "leave", %{"rev" => r, "entity_id" => id})
      true -> push(a, "cursor", %{"rev" => r})
    end

    a
  end

  defp local(s, {:delete, id}) do
    e = s.d.entities[id]
    check(e != nil and is_nil(s.d.grants[e["group"]]), :missing_or_busy)
    check(not Enum.any?(s.d.entities, fn {_, row} -> row["parent_id"] == id end), :has_children)
    r = s.d.rev + 1

    a =
      save(s, %{
        s.d
        | rev: r,
          entities: Map.delete(s.d.entities, id),
          deleted: Map.put(s.d.deleted, id, r)
      })

    if visible(s, e),
      do: push(a, "delete", %{"rev" => r, "entity_id" => id}),
      else: push(a, "cursor", %{"rev" => r})

    a
  end

  defp local(s, {:command, id, target, name, args, deadline, expected, pid}) do
    e = s.d.entities[target]
    check(s.ready == true and visible(s, e), :offline)
    check(map_size(s.waiters) < 256, :overloaded)

    check(
      id?(id) and is_nil(s.d.commands[id]) and integer?(deadline) and deadline > now(s),
      :duplicate_or_expired
    )

    check(
      (expected == nil or expected == e["rev"]) and
        typed?(args, s.types[e["type"]].commands[name]),
      :invalid_command
    )

    a = save(s, put_in(s.d, [:commands, id], :unknown))

    push(a, "command", %{
      "id" => id,
      "entity_id" => target,
      "name" => name,
      "args" => args,
      "deadline" => deadline,
      "expected" => expected
    })

    %{a | waiters: Map.put(a.waiters, id, {pid, deadline})}
  end

  defp receive_message(s, m, "ping") do
    push(s, "pong", %{"ref" => m["id"], "at" => now(s)})
    %{s | until: mono(s) + s.lease}
  end

  defp receive_message(s, _, "refresh") do
    check(map_size(s.d.grants) == 0, :handoff_required)
    snapshot(%{s | resyncs: s.resyncs + 1})
  end

  defp receive_message(s, m, "ready") do
    check(is_list(s.ready) and m["ref"] in s.ready, :baseline)
    if m["ref"] == hd(s.ready), do: %{s | ready: true}, else: s
  end

  defp receive_message(s, m, "acquire") do
    group = m["group"]
    check(m["rev"] === s.d.rev, :stale_baseline)
    check(s.ready == true and s.rate == 1, :not_ready)
    check(is_nil(s.d.grants[group]), :busy)
    check(id?(group), :unavailable)
    check(map_size(s.d.grants) < s.max_groups, :capacity)
    group_rows = Enum.filter(s.d.entities, fn {_, e} -> e["group"] == group end)
    # A just-released pose may lead the server by the permitted clock skew.
    # Regrant every body at the latest common boundary, never before it.
    now = now(s)
    body_rows = Enum.reject(group_rows, fn {_, e} -> child?(e) end)
    t = Enum.reduce(body_rows, now, fn {_, e}, at -> max(at, e["motion"]["at"]) end)
    check(t <= now + 250, :clock_skew)
    members = Map.new(group_rows, fn {id, e} -> {id, current(s, e, t)} end)

    check(
      body_rows != [] and
        Enum.all?(members, fn {_, e} -> visible(s, e) and e["grounded"] != true end),
      :unavailable
    )

    token = uid()

    grant = %{
      ids: Map.keys(members),
      body_ids: Enum.map(body_rows, &elem(&1, 0)),
      token: token,
      seq: 0,
      at: t,
      issued: t,
      sample_due: mono(s) + s.lease
    }

    bodies = Map.new(grant.body_ids, fn id -> {id, members[id]["motion"]} end)

    packet = %{
      "ref" => m["id"],
      "group" => group,
      "token" => token,
      "at" => t,
      "properties" => Fields.handoff(s.types, members),
      "bodies" => bodies
    }

    check(byte_size(JSON.encode!(packet)) < 65000, :oversize)

    a =
      save(s, %{
        s.d
        | entities: Map.merge(s.d.entities, members),
          grants: Map.put(s.d.grants, group, grant)
      })

    push(a, "grant", packet)
    a
  end

  defp receive_message(s, m, kind) when kind in ["sample", "release"] do
    group = m["group"]
    g = s.d.grants[group]

    previous = s.d.released[group]
    release_key = {m["token"], m["id"]}
    signature = if kind == "release", do: fingerprint(m, ~w(bodies properties seq at))

    if kind == "release" and match?({^release_key, _}, previous) do
      check(previous == {release_key, signature}, :id_conflict)
      push(s, "released", %{"ref" => m["id"], "group" => group})
      s
    else
      check(g != nil and g.token == m["token"], :invalid_grant)
      clock = now(s)

      check(
        integer?(m["seq"]) and m["seq"] > g.seq and integer?(m["at"]) and m["at"] >= g.at and
          m["at"] > clock - s.lease and m["at"] <= clock + 250,
        :stale
      )

      b = m["bodies"]

      check(
        is_map(b) and map_size(b) == length(g.body_ids) and
          Enum.all?(g.body_ids, fn id -> valid?(b[id]) and b[id]["at"] == m["at"] end),
        :motion
      )

      properties = Map.get(m, "properties", %{})
      check(Fields.checkpoint?(s, g.ids, properties), :invalid_properties)

      entities =
        Enum.reduce(g.ids, s.d.entities, fn id, acc ->
          acc = if Map.has_key?(b, id), do: put_in(acc, [id, "motion"], b[id]), else: acc

          case Map.fetch(properties, id) do
            :error -> acc
            {:ok, patch} -> update_in(acc, [id, "fields"], &Map.merge(&1, patch))
          end
        end)

      s = %{s | last_age: now(s) - m["at"]}
      s.observe.(:sample_age, s.last_age)

      if kind == "release" do
        a =
          save(s, %{
            s.d
            | entities: entities,
              grants: Map.delete(s.d.grants, group),
              released: Map.put(s.d.released, group, {release_key, signature})
          })

        push(a, "released", %{"ref" => m["id"], "group" => group})
        if Enum.any?(g.ids, fn id -> not a.interest.(entities[id]) end), do: snapshot(a), else: a
      else
        save(s, %{
          s.d
          | entities: entities,
            grants:
              Map.put(s.d.grants, group, %{
                g
                | seq: m["seq"],
                  at: m["at"],
                  sample_due: mono(s) + s.lease
              })
        })
      end
    end
  end

  defp receive_message(s, m, "create") do
    id = m["id"]
    check(s.ready == true and function_exported?(s.host, :create, 2), :creation_disabled)
    check(Map.has_key?(s.types, m["type"]), :unknown_type)

    signature = fingerprint(m, ~w(type args))

    {a, target} =
      case Map.fetch(s.d.created, id) do
        {:ok, {^signature, target}} ->
          {s, target}

        {:ok, _} ->
          throw({:reject, :id_conflict})

        :error ->
          case s.host.create(s.d, Map.take(m, ["id", "type", "args"])) do
            {:ok, e} ->
              e = resolve_group(s.d.entities, e)
              target = e["entity_id"]

              check(
                e["type"] == m["type"] and visible(s, e) and is_nil(s.d.entities[target]),
                :creation_denied
              )

              d = put_in(s.d, [:created, id], {signature, target})
              {local(%{s | d: d}, {:put, e}), target}

            _ ->
              throw({:reject, :creation_denied})
          end
      end

    push(a, "created", %{"ref" => id, "entity_id" => target})
    a
  end

  defp receive_message(s, m, "event") do
    id = m["id"]

    check(is_nil(m["token"]) or id?(m["token"]), :invalid_event)
    signature = fingerprint(m, ~w(entity_id name args at token))

    {a, result} =
      case Map.fetch(s.d.reports, id) do
        {:ok, {^signature, r}} ->
          {s, r}

        {:ok, _} ->
          throw({:reject, :id_conflict})

        :error ->
          e = s.d.entities[m["entity_id"]]

          check(
            visible(s, e) and integer?(m["at"]) and m["at"] <= now(s) + 250 and
              typed?(m["args"], s.types[e["type"]].events[m["name"]]),
            :invalid_event
          )

          g = s.d.grants[e["group"]]
          mode = if g && g.token == m["token"] && m["at"] >= g.issued, do: :live, else: :reconcile

          case s.host.report(s.d, m, mode) do
            {:patch, patch, r} ->
              # Stage the receipt so the edit and its retry result share the
              # same durable commit. A no-op patch still needs its receipt.
              d = put_in(s.d, [:reports, id], {signature, r})
              a = local(%{s | d: d}, {:put_fields, m["entity_id"], patch})
              {if(a.d.rev == d.rev, do: save(a, d), else: a), r}

            {d, r} ->
              check(
                d.entities === s.d.entities and d.grants === s.d.grants and
                  Map.get(d, :simulation_clock) === s.d.simulation_clock,
                :invalid_event
              )

              {save(s, put_in(d, [:reports, id], {signature, r})), r}
          end
      end

    push(a, "committed", %{"ref" => id, "result" => result})
    a
  end

  defp receive_message(s, m, k) when k in ["receipt", "result"] do
    id = m["ref"]
    check(Map.has_key?(s.waiters, id), :unknown_command)
    {pid, _} = s.waiters[id]

    if k == "receipt" do
      send(pid, {:command, id, :received})
      s
    else
      check(is_binary(m["result"]) and byte_size(m["result"]) <= 1024, :result)
      a = save(s, put_in(s.d, [:commands, id], m["result"]))
      send(pid, {:command, id, m["result"]})
      %{a | waiters: Map.delete(a.waiters, id)}
    end
  end

  defp receive_message(_, _, _), do: throw({:reject, :unsupported})
end
