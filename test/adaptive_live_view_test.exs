defmodule AdaptiveLiveViewTest do
  use ExUnit.Case, async: false

  alias AdaptiveLiveView.{Gateway, Governor}

  defmodule Adapter do
    @behaviour AdaptiveLiveView.Adapter

    @impl true
    def context(%{assigns: %{actor: actor}}), do: {:ok, actor}
    def context(_socket), do: {:error, :unauthorized}

    @impl true
    def state(_actor), do: %{version: 7}

    @impl true
    def apply(actor, operation) do
      send(self(), {:applied, actor, operation})

      case operation.payload["value"] do
        "wait" -> {:retry, :temporarily_unavailable}
        _value -> {:committed, nil}
      end
    end
  end

  defmodule View do
    use Phoenix.LiveView
    use AdaptiveLiveView, adapter: Adapter

    adaptive_event("validate", mode: :local_only, projection: :required, field: "profile")

    adaptive_event("save",
      mode: :deferred,
      projection: :set,
      field: "profile",
      coalesce: :latest
    )

    adaptive_event("like", mode: :deferred, projection: :toggle, field: "liked")
    adaptive_event("important", mode: :server_only)

    def render(assigns), do: ~H"<div></div>"
  end

  setup do
    Governor.set_mode(:auto)
    on_exit(fn -> Governor.set_mode(:auto) end)
    %{policies: AdaptiveLiveView.manifest(View), socket: %{assigns: %{actor: "account-7"}}}
  end

  test "exports policies for the shared hook", %{policies: policies} do
    assert policies["save"] == %{
             mode: :deferred,
             projection: :set,
             field: "profile",
             input: "profile",
             max_length: 1_024,
             coalesce: "latest"
           }

    assert %{mode: :local_only, projection: :required} = policies["validate"]
    assert policies["important"] == %{mode: :server_only}
    refute Map.has_key?(policies, "undeclared")
  end

  test "degraded mode denies adaptive work and broadcasts the new budget", %{
    socket: socket,
    policies: policies
  } do
    Governor.subscribe()
    assert %{mode: "degraded", limit: 0} = Governor.set_mode(:degraded)
    assert_receive {Governor, %{mode: "degraded", limit: 0}}

    assert %{results: [], budget: %{mode: "degraded"}} =
             Gateway.sync(Adapter, socket, policies, %{"operations" => [operation(1)]})

    refute_received {:applied, _, _}
    refute Map.has_key?(Gateway.budget(Adapter, socket), :state)

    assert %{mode: "recovery", limit: 2} = Governor.set_mode(:recovery)
    assert_receive {Governor, %{mode: "recovery", limit: 2}}

    assert %{results: [], budget: %{mode: "recovery", limit: 2}} =
             Gateway.sync(Adapter, socket, policies, %{
               "operations" => Enum.map(1..3, &operation/1)
             })

    refute_received {:applied, _, _}
  end

  test "validates the manifest, envelope and authenticated context", %{
    socket: socket,
    policies: policies
  } do
    forged = operation(1) |> Map.put("actor", "other")
    local = %{operation(2) | "action" => "validate"}
    server_only = %{operation(3) | "action" => "important"}
    unknown = %{operation(4) | "action" => "unknown"}
    wrong_schema = %{operation(5) | "schema_version" => 2}
    nonboolean_like = %{operation(6) | "action" => "like"}

    operations = [forged, local, server_only, unknown, wrong_schema, nonboolean_like]
    reply = Gateway.sync(Adapter, socket, policies, %{"operations" => operations})

    assert Enum.map(reply.results, & &1.status) == [
             "committed",
             "rejected",
             "rejected",
             "rejected",
             "rejected",
             "rejected"
           ]

    assert reply.state == %{version: 7}
    assert_received {:applied, "account-7", %{op_id: "operation-number-1"}}
    refute_received {:applied, _, _}

    assert %{error: "unauthorized", results: [%{status: "rejected", reason: "unauthorized"}]} =
             Gateway.sync(Adapter, %{}, policies, %{"operations" => [forged]})

    refute_received {:applied, _, _}
  end

  test "a retry stops the batch before later operations", %{socket: socket, policies: policies} do
    operations = [operation(1), operation(2, "wait"), operation(3)]
    reply = Gateway.sync(Adapter, socket, policies, %{"operations" => operations})

    assert [
             %{op_id: "operation-number-1", status: "committed"},
             %{op_id: "operation-number-2", status: "retry"}
           ] = reply.results

    assert_received {:applied, "account-7", %{op_id: "operation-number-1"}}
    assert_received {:applied, "account-7", %{op_id: "operation-number-2"}}
    refute_received {:applied, _, _}
  end

  test "an abandoned permit is released when its owner exits" do
    Governor.set_mode(:recovery)
    parent = self()

    {worker, monitor} =
      spawn_monitor(fn ->
        for _ <- 1..3, do: assert({:ok, _, _} = Governor.checkout(1))
        send(parent, :saturated)

        receive do
          :exit -> :ok
        end
      end)

    assert_receive :saturated
    assert {:busy, %{retry_after_ms: retry}} = Governor.checkout(1)
    assert retry > 0
    send(worker, :exit)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}

    assert_eventually(fn -> Governor.checkout(1) end)
  end

  defp assert_eventually(fun, attempts \\ 20)
  defp assert_eventually(_fun, 0), do: flunk("permit was not released")

  defp assert_eventually(fun, attempts) do
    case fun.() do
      {:ok, ref, _budget} ->
        Governor.checkin(ref)

      {:busy, _budget} ->
        Process.sleep(5)
        assert_eventually(fun, attempts - 1)
    end
  end

  defp operation(sequence, value \\ "Name") do
    %{
      "op_id" => "operation-number-#{sequence}",
      "action" => "save",
      "target_id" => "default",
      "payload" => %{"value" => value},
      "base_version" => 7,
      "schema_version" => 1
    }
  end
end
