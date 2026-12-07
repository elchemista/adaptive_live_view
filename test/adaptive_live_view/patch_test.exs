defmodule AdaptiveLiveView.PatchTest do
  use ExUnit.Case, async: true

  alias AdaptiveLiveView.Patch

  defp comments(range), do: Enum.map(range, &%{id: "c#{&1}", value: "comment #{&1}"})

  test "a scalar change is a single replace" do
    assert Patch.diff(%{version: 1, title: "A"}, %{version: 2, title: "B"}) |> MapSet.new() ==
             MapSet.new([
               %{op: "replace", path: "/title", value: "B"},
               %{op: "replace", path: "/version", value: 2}
             ])
  end

  test "an appended item in a sliding window is one remove and one add" do
    old = %{version: 1, comments: comments(1..50)}
    new = %{version: 2, comments: comments(2..51)}

    assert [
             %{op: "remove", path: "/comments/0"},
             %{op: "add", path: "/comments/-", value: %{id: "c51"}}
           ] = Patch.diff(old, new) |> Enum.reject(&(&1.path == "/version"))
  end

  test "an item edited in place is patched at its index" do
    old = %{comments: comments(1..3)}
    new = %{comments: List.replace_at(comments(1..3), 1, %{id: "c2", value: "edited"})}
    assert Patch.diff(old, new) == [%{op: "replace", path: "/comments/1/value", value: "edited"}]
  end

  test "a reordered list falls back to replacing the list" do
    old = %{comments: comments(1..3)}
    new = %{comments: Enum.reverse(comments(1..3))}
    assert [%{op: "replace", path: "/comments"}] = Patch.diff(old, new)
  end

  test "added and removed keys, escaped paths and unchanged values" do
    assert Patch.diff(%{"a/b" => 1, gone: true, same: [1]}, %{"a/b" => 2, new: nil, same: [1]})
           |> MapSet.new() ==
             MapSet.new([
               %{op: "add", path: "/new", value: nil},
               %{op: "remove", path: "/gone"},
               %{op: "replace", path: "/a~1b", value: 2}
             ])

    assert Patch.diff(%{a: 1}, %{a: 1}) == []
  end
end
