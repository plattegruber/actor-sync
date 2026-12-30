defmodule ActorSync.Motion do
  def integer?(n), do: is_integer(n) and n >= 0 and n <= 9_007_199_254_740_991
  def id?(s), do: is_binary(s) and byte_size(s) in 1..128 and String.valid?(s)

  defp vector?(x, n),
    do: is_list(x) and length(x) == n and Enum.all?(x, &(is_number(&1) and abs(&1) < 1.0e15))

  def valid?(
        %{
          "frame" => "world",
          "origin" => 0,
          "p" => p,
          "q" => q,
          "v" => v,
          "w" => w,
          "sleeping" => z,
          "at" => t
        } = m
      ) do
    map_size(m) == 8 and integer?(t) and is_boolean(z) and vector?(p, 3) and vector?(v, 3) and
      vector?(w, 3) and vector?(q, 4) and abs(Enum.sum(Enum.map(q, &(&1 * &1))) - 1) < 0.00001
  end

  def valid?(_), do: false

  def typed?(values, types)
      when is_map(values) and is_map(types) and map_size(values) == map_size(types) do
    Enum.all?(types, fn {k, t} ->
      case t do
        :string ->
          is_binary(values[k]) and byte_size(values[k]) <= 1024 and String.valid?(values[k])

        :entity_id ->
          id?(values[k])

        :boolean ->
          is_boolean(values[k])

        :integer ->
          integer?(values[k])

        :double ->
          is_number(values[k]) and abs(values[k]) <= 9_007_199_254_740_991
      end
    end)
  end

  def typed?(_, _), do: false
end
