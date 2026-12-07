defmodule AdaptiveLiveView.Patch do
  @moduledoc false
  # Computes RFC 6902 JSON Patch operations between two canonical projections,
  # so a re-render sends only what changed instead of the whole state.
  #
  # Maps are compared key by key. Lists of items with an `id` are compared by
  # identity, which turns the common cases (items appended, items dropped from
  # the front of a sliding window, an item edited in place) into small
  # operations. Anything else is replaced as a whole value. Operations are
  # returned in application order.

  @doc "Returns the operations that turn `old` into `new`."
  def diff(old, new), do: diff(old, new, "")

  defp diff(same, same, _path), do: []

  defp diff(old, new, path)
       when is_map(old) and is_map(new) and not is_struct(old) and not is_struct(new) do
    old = stringify(old)
    new = stringify(new)

    removals =
      for {key, _value} <- old, not Map.has_key?(new, key), do: op("remove", child(path, key))

    changes =
      Enum.flat_map(new, fn {key, value} ->
        case Map.fetch(old, key) do
          {:ok, previous} -> diff(previous, value, child(path, key))
          :error -> [op("add", child(path, key), value)]
        end
      end)

    removals ++ changes
  end

  defp diff(old, new, path) when is_list(old) and is_list(new) do
    list_diff(old, new, path) || [op("replace", path, new)]
  end

  defp diff(_old, new, path), do: [op("replace", path, new)]

  # Same identities in the same order, after dropping some from the front and
  # appending some at the end. Returns nil when that does not describe the change.
  defp list_diff(old, new, path) do
    old_ids = Enum.map(old, &id/1)
    new_ids = Enum.map(new, &id/1)

    if old != [] and new != [] and Enum.all?(old_ids ++ new_ids, &(&1 != nil)) do
      dropped =
        Enum.find(0..length(old), fn n -> List.starts_with?(new_ids, Enum.drop(old_ids, n)) end)

      kept = Enum.drop(old, dropped)
      {in_place, appended} = Enum.split(new, length(kept))

      edits =
        kept
        |> Enum.zip(in_place)
        |> Enum.with_index()
        |> Enum.flat_map(fn {{before, now}, index} -> diff(before, now, "#{path}/#{index}") end)

      ops =
        List.duplicate(op("remove", path <> "/0"), dropped) ++
          edits ++ Enum.map(appended, &op("add", path <> "/-", &1))

      # A patch with more operations than the list has items saves nothing.
      if length(ops) <= length(new), do: ops
    end
  end

  defp id(%{"id" => id}), do: id
  defp id(%{id: id}), do: id
  defp id(_item), do: nil

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  # RFC 6901 escaping of a path segment.
  defp child(path, key),
    do: path <> "/" <> (key |> String.replace("~", "~0") |> String.replace("/", "~1"))

  defp op(op, path), do: %{op: op, path: path}
  defp op(op, path, value), do: %{op: op, path: path, value: value}
end
