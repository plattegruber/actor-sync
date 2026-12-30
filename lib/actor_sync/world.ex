defmodule ActorSync.World do
  use GenServer
  import ActorSync.Motion
  alias ActorSync.Fields
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])
  defp uid, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
  defp now(%{rate: rate} = s) when rate == 1, do: s.clock.()
  defp now(s), do: s.epoch + round((s.clock.() - s.epoch) * s.rate)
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
      {:ok, listener} -> load_world(Map.put(Map.new(opts), :listener, listener))
      {:error, reason} -> {:stop, reason}
    end
  end

  defp load_world(o) do
    o = Map.update!(o, :types, &Fields.prepare/1)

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
        o.host.load(o.store)
      )

    s =
      Map.merge(
        %{
          lease: 5000,
          interest: fn _ -> true end,
          poses: false,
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

    for {id, e} <- d.entities do
      schema = s.types[e["type"]]

      unless schema && schema.version == e["schema"] && typed?(e["fields"], schema.fields) do
        raise ArgumentError, "stored entity #{id} has incompatible fields for #{e["type"]}"
      end
    end

    true = id?(s.world) and Map.get(d, :world, s.world) == s.world
    true = is_number(s.rate) and s.rate >= 0
    s = Map.put(s, :epoch, s.clock.())
    d = Map.put(d, :world, s.world)

    true =
      s.heartbeat > 0 and s.lease >= 3 * s.heartbeat and s.interval > 0 and s.interval < s.lease

    s = Map.put(s, :d, d)
    Process.send_after(self(), :tick, 50)
    {:ok, recover(save(s, d), :restart)}
  end

  defp recover(s, reason) do
    if map_size(s.d.grants) == 0 do
      s
    else
      t = now(s)

      entities =
        Enum.reduce(s.d.grants, s.d.entities, fn {_, g}, acc ->
          Enum.reduce(g.ids, acc, fn id, a ->
            Map.update!(a, id, &s.host.advance(&1, t, reason))
          end)
        end)

      s.observe.(:fallback, reason)
      save(s, %{s.d | entities: entities, grants: %{}})
    end
  end

  defp end_session(s) do
    for {id, {pid, _}} <- s.waiters, do: send(pid, {:command, id, :unknown})
    %{s | peer: nil, ready: false, waiters: %{}, session: ""}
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
    do: if(Map.has_key?(s.d.grants, e["group"]), do: e, else: s.host.advance(e, t, :read))

  defp visible(s, e), do: e != nil and (Map.has_key?(s.d.grants, e["group"]) or s.interest.(e))

  defp poses(s) do
    if s.poses and s.ready == true and mono(s) >= s.next_pose do
      t = now(s)
      s = %{s | next_pose: mono(s) + s.interval}

      bodies =
        for {id, e} <- s.d.entities,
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

  defp snapshot(s) do
    t = now(s)
    tag = uid()
    rows = for {_, e} <- s.d.entities, visible(s, e), do: current(s, e, t)
    push(s, "begin", %{"rev" => s.d.rev, "count" => length(rows)})

    send(
      s.peer,
      {:snapshot, envelope(s, "item", %{}), rows}
    )

    push(s, "end", %{"rev" => s.d.rev, "id" => tag})
    %{s | ready: tag}
  end

  defp versions(s), do: Map.new(s.types, fn {k, v} -> {k, v.version} end)

  def handle_call(:listener, _, s), do: {:reply, s.listener, s}

  def handle_call({:outcome, id}, _, s), do: {:reply, Map.fetch(s.d.commands, id), s}

  def handle_call(:status, _, state) do
    s = expire(state)
    t = now(s)
    entities = Map.new(s.d.entities, fn {id, e} -> {id, current(s, e, t)} end)

    owners =
      Map.new(entities, fn {id, e} ->
        {id, if(s.d.grants[e["group"]], do: :physics, else: :host)}
      end)

    {:reply,
     %{
       world: s.world,
       session: s.session,
       version: 1,
       connected: s.peer != nil,
       ready: s.ready == true,
       rev: s.d.rev,
       entities: entities,
       owners: owners,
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

          check(
            is_map(m["schemas"]) and
              Enum.all?(versions(s), fn {k, v} -> m["schemas"][k] === v end),
            :schema
          )

          check(
            m["field_bindings"] === 1 or
              Enum.all?(s.types, fn {_, schema} -> map_size(schema.delegated) == 0 end),
            :field_bindings_required
          )

          check(s.peer == nil and map_size(s.d.grants) == 0, :busy)
          Process.monitor(pid)

          a = %{
            s
            | peer: pid,
              session: uid(),
              until: mono(s) + s.lease,
              connections: s.connections + 1,
              poses: m["poses"] == true,
              next_pose: mono(s)
          }

          push(a, "welcome", %{
            "ref" => m["id"],
            "lease" => s.lease,
            "heartbeat" => s.heartbeat,
            "interval" => s.interval,
            "at" => now(s),
            "schemas" => versions(s),
            "field_bindings" => Fields.manifest(s.types),
            "max_line" => 65536,
            "poses" => a.poses
          })

          snapshot(a)
        else
          check(pid == s.peer and m["session"] == s.session, :session)
          receive_message(s, m, m["kind"])
        end

      {:reply, :ok, next}
    catch
      {:reject, reason} ->
        ref = if id?(m["id"]), do: m["id"], else: ""

        write(
          pid,
          envelope(if(pid == s.peer, do: s, else: %{s | session: ""}), "error", %{
            "ref" => ref,
            "reason" => to_string(reason)
          })
        )

        s.observe.(:reject, reason)
        {:reply, :ok, %{s | rejections: s.rejections + 1}}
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

  defp local(s, {:put, e}) do
    id = e["entity_id"]
    type = s.types[e["type"]]
    old = s.d.entities[id]
    check(id?(id) and id?(e["group"]) and type != nil and is_nil(s.d.deleted[id]), :entity)
    check(typed?(e["fields"], type.fields) and valid?(e["motion"]), :values)
    check(old == nil or (old["group"] == e["group"] and old["type"] == e["type"]), :identity)
    check(old != nil or is_nil(s.d.grants[e["group"]]), :busy)

    if old do
      changed = for {k, v} <- e["fields"], old["fields"][k] !== v, do: k
      check(Fields.allowed?(s, old, changed), :field_authority)
    end

    check(is_nil(s.d.grants[e["group"]]) or e["grounded"] != true, :handoff_required)

    if old && !s.d.grants[e["group"]] do
      check(e["motion"]["at"] >= old["motion"]["at"], :stale_motion)
    end

    check(byte_size(JSON.encode!(e)) < 64000, :oversize)
    r = s.d.rev + 1

    e =
      Map.merge(e, %{"schema" => type.version, "binding" => to_string(type.binding), "rev" => r})

    e = if s.d.grants[e["group"]], do: Map.put(e, "motion", old["motion"]), else: e
    a = save(s, %{s.d | rev: r, entities: Map.put(s.d.entities, id, e)})

    cond do
      visible(a, e) -> push(a, "put", %{"rev" => r, "entity" => current(a, e, now(a))})
      visible(s, old) -> push(a, "leave", %{"rev" => r, "entity_id" => id})
      true -> push(a, "cursor", %{"rev" => r})
    end

    a
  end

  defp local(s, {:delete, id}) do
    e = s.d.entities[id]
    check(e != nil and is_nil(s.d.grants[e["group"]]), :missing_or_busy)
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
    check(is_binary(s.ready) and m["ref"] == s.ready, :baseline)
    %{s | ready: true}
  end

  defp receive_message(s, m, "acquire") do
    group = m["group"]
    check(s.ready == true and s.rate == 1, :not_ready)
    check(m["rev"] === s.d.rev, :stale_baseline)
    check(is_nil(s.d.grants[group]), :busy)
    group_rows = Enum.filter(s.d.entities, fn {_, e} -> e["group"] == group end)
    # A just-released pose may lead the server by the permitted clock skew.
    # Regrant every body at the latest common boundary, never before it.
    now = now(s)
    t = Enum.reduce(group_rows, now, fn {_, e}, at -> max(at, e["motion"]["at"]) end)
    check(t <= now + 250, :clock_skew)
    members = Map.new(group_rows, fn {id, e} -> {id, current(s, e, t)} end)

    check(
      map_size(members) > 0 and
        Enum.all?(members, fn {_, e} -> visible(s, e) and e["grounded"] != true end),
      :unavailable
    )

    token = uid()

    grant = %{
      ids: Map.keys(members),
      token: token,
      seq: 0,
      at: t,
      issued: t,
      sample_due: mono(s) + s.lease
    }

    bodies = Map.new(members, fn {id, e} -> {id, e["motion"]} end)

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
        is_map(b) and map_size(b) == length(g.ids) and
          Enum.all?(g.ids, fn id -> valid?(b[id]) and b[id]["at"] == m["at"] end),
        :motion
      )

      properties = Map.get(m, "properties", %{})
      check(Fields.checkpoint?(s, g.ids, properties), :invalid_properties)

      entities =
        Enum.reduce(g.ids, s.d.entities, fn id, acc ->
          acc = put_in(acc, [id, "motion"], b[id])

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
              check(d.entities === s.d.entities and d.grants === s.d.grants, :invalid_event)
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
