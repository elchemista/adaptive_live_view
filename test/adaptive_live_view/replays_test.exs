defmodule AdaptiveLiveView.ReplaysTest do
  use ExUnit.Case, async: true

  alias AdaptiveLiveView.Replays

  defp key, do: {"scope", "op-#{System.unique_integer([:positive])}-xxxxxxxxxxxx"}

  test "a replay runs once; later claims are duplicates" do
    key = key()
    assert Replays.claim(key) == :ok
    assert Replays.claim(key) == :duplicate
    Replays.done(key)
    assert Replays.claim(key) == :duplicate
  end

  test "a replay still running in another live process is a duplicate" do
    key = key()
    parent = self()

    pid =
      spawn(fn ->
        send(parent, Replays.claim(key))
        receive do: (:stop -> :ok)
      end)

    assert_receive :ok
    assert Replays.claim(key) == :duplicate
    send(pid, :stop)
  end

  test "a replay whose process crashed before rendering can run again" do
    key = key()
    {pid, ref} = spawn_monitor(fn -> :ok = Replays.claim(key) end)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    assert Replays.claim(key) == :ok
  end

  test "a released claim (the governor was busy) can be sent again" do
    key = key()
    assert Replays.claim(key) == :ok
    Replays.release(key)
    assert Replays.claim(key) == :ok
  end
end
