defmodule AdaptiveLiveView.PatchRoundtripTest do
  use ExUnit.Case, async: true

  alias AdaptiveLiveView.Patch

  @moduletag :node
  @cases 500

  test "patches computed in Elixir rebuild the new state in the browser runtime" do
    node = System.find_executable("node") || flunk("node is required for this test")
    :rand.seed(:exsss, {1, 2, 3})

    cases =
      for _ <- 1..@cases do
        old = random_state()
        new = evolve(old)
        %{old: old, new: new, ops: Patch.diff(old, new)}
      end

    path =
      Path.join(
        System.tmp_dir!(),
        "adaptive_patch_cases_#{System.unique_integer([:positive])}.json"
      )

    File.write!(path, JSON.encode!(cases))

    {output, status} =
      System.cmd(node, ["test/js/apply_fixture.mjs", path], stderr_to_stdout: true)

    File.rm(path)
    assert status == 0, output
  end

  defp random_state do
    %{
      "version" => :rand.uniform(1_000),
      "title" => word(),
      "flags" => %{"following" => :rand.uniform(2) == 1, "a/b~c" => word()},
      "comments" => for(i <- 1..:rand.uniform(8), do: %{"id" => "c#{i}", "value" => word()})
    }
  end

  defp evolve(state) do
    comments = state["comments"]
    last = length(comments)

    comments =
      case :rand.uniform(6) do
        1 ->
          comments ++
            for(i <- 1..:rand.uniform(3), do: %{"id" => "c#{last + i}", "value" => word()})

        2 ->
          Enum.drop(comments, :rand.uniform(2)) ++ [%{"id" => "c#{last + 1}", "value" => word()}]

        3 ->
          List.update_at(comments, :rand.uniform(last) - 1, &Map.put(&1, "value", word()))

        4 ->
          Enum.shuffle(comments)

        5 ->
          []

        6 ->
          comments
      end

    flags =
      if :rand.uniform(2) == 1,
        do: state["flags"] |> Map.delete("a/b~c") |> Map.put("new~key", :rand.uniform(9)),
        else: Map.put(state["flags"], "following", not state["flags"]["following"])

    %{state | "version" => state["version"] + 1, "comments" => comments, "flags" => flags}
    |> then(fn s -> if :rand.uniform(2) == 1, do: Map.put(s, "title", word()), else: s end)
  end

  defp word, do: for(_ <- 1..6, into: "", do: <<Enum.random(?a..?z)>>)
end
