defmodule AdaptiveLiveViewTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import AdaptiveLiveView.GovernorHelpers
  alias AdaptiveLiveView.{Gateway, Governor}

  defmodule Adapter do
    @behaviour AdaptiveLiveView.Adapter

    @impl true
    def context(%{assigns: %{actor: "raise"}}), do: raise("database down")
    def context(%{assigns: %{actor: actor}}), do: {:ok, actor}
    def context(_socket), do: {:error, :unauthorized}

    @impl true
    def state("plain"), do: %{version: 7}
    def state("broken-state"), do: {:error, :unavailable}
    def state(_actor), do: {:ok, %{version: 7}}

    @impl true
    def apply(actor, operation) do
      send(self(), {:applied, actor, operation})

      case operation.payload["value"] do
        "wait" -> {:retry, :temporarily_unavailable}
        "explode" -> raise "constraint failed"
        "nonsense" -> :ok
        "unknown-status" -> {:applied, nil}
        "reject" -> {:rejected, "invalid_text"}
        _value -> {:committed, nil}
      end
    end
  end

  defmodule View do
    use Phoenix.LiveView

    use AdaptiveLiveView,
      adapter: Adapter,
      pause_refresh: [:profile_changed, :post_changed],
      root: false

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

  defmodule RootView do
    use Phoenix.LiveView
    use AdaptiveLiveView, adapter: Adapter, state: :canonical, only: [:show]

    adaptive_event("save", mode: :deferred, projection: :set, field: "profile")

    def render(assigns) do
      ~H"""
      <p data-adaptive-text="profile">{@canonical.profile}</p>
      """
    end
  end

  defmodule EditOnlyView do
    use Phoenix.LiveView

    use AdaptiveLiveView,
      adapter: Adapter,
      only: [:edit],
      pause_refresh: [:profile_changed],
      root: false

    adaptive_event("save", mode: :deferred, projection: :set, field: "profile")

    def render(assigns), do: ~H"<div></div>"
  end

  setup do
    fresh_mode(:normal)
    on_exit(fn -> Governor.set_mode(:auto) end)
    %{policies: AdaptiveLiveView.manifest(View), socket: %{assigns: %{actor: "account-7"}}}
  end

  describe "manifest" do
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
  end

  describe "gateway" do
    test "degraded mode denies adaptive work and the budget follows the mode", %{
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

      refute Map.has_key?(reply, :state)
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

    test "an exception in apply becomes a retry and stops the batch", %{
      socket: socket,
      policies: policies
    } do
      log =
        capture_log(fn ->
          reply =
            Gateway.sync(Adapter, socket, policies, %{
              "operations" => [operation(1, "explode"), operation(2)]
            })

          assert [%{status: "retry", reason: "adapter_error"}] = reply.results
          refute Map.has_key?(reply, :state)
        end)

      assert log =~ "constraint failed"
    end

    test "an invalid adapter result is rejected instead of being retried forever", %{
      socket: socket,
      policies: policies
    } do
      log =
        capture_log(fn ->
          reply =
            Gateway.sync(Adapter, socket, policies, %{
              "operations" => [operation(1, "nonsense"), operation(2, "unknown-status")]
            })

          assert [
                   %{status: "rejected", reason: "invalid_adapter_result"},
                   %{status: "rejected", reason: "invalid_adapter_result"}
                 ] = reply.results
        end)

      assert log =~ "returned an invalid value"
    end

    test "a failing context replies unavailable without crashing the caller", %{
      policies: policies
    } do
      socket = %{assigns: %{actor: "raise"}}

      capture_log(fn ->
        assert %{error: "unavailable", results: []} =
                 Gateway.sync(Adapter, socket, policies, %{"operations" => [operation(1)]})

        assert %{error: "unavailable"} = Gateway.budget(Adapter, socket)
      end)

      eventually(fn -> Governor.diagnostics().inflight == 0 end)
    end

    test "reads the projection only when the client asks for it", %{
      socket: socket,
      policies: policies
    } do
      rejected = %{"operations" => [operation(1, "reject")]}
      refute Map.has_key?(Gateway.sync(Adapter, socket, policies, rejected), :state)

      assert %{state: %{version: 7}} =
               Gateway.sync(Adapter, socket, policies, Map.put(rejected, "state", true))

      refute Map.has_key?(Gateway.sync(Adapter, socket, policies, sync_params()), :state)

      plain = %{assigns: %{actor: "plain"}}

      assert %{state: %{version: 7}} =
               Gateway.sync(Adapter, plain, policies, %{
                 "operations" => [operation(2)],
                 "state" => true
               })

      broken = %{assigns: %{actor: "broken-state"}}

      reply =
        Gateway.sync(Adapter, broken, policies, %{"operations" => [operation(3)], "state" => true})

      assert [%{status: "committed"}] = reply.results
      refute Map.has_key?(reply, :state)
    end
  end

  describe "LiveView hooks" do
    test "only: is checked against the current live_action after a patch" do
      socket = socket(EditOnlyView, :index)

      assert {:halt, %{error: "adaptive_disabled"}, _socket} =
               AdaptiveLiveView.__handle_event__("adaptive:sync", sync_params(), socket)

      assert {:cont, _socket} = AdaptiveLiveView.__handle_event__("save", %{}, socket)

      patched = put_in(socket.assigns.live_action, :edit)

      assert {:halt, %{results: [%{status: "committed"}]}, _socket} =
               AdaptiveLiveView.__handle_event__("adaptive:sync", sync_params(), patched)

      assert {:halt, %{error: "adaptive_binding_required"}, _socket} =
               AdaptiveLiveView.__handle_event__("save", %{}, patched)

      assert {:cont, _socket} = AdaptiveLiveView.__handle_event__("other", %{}, patched)
    end

    test "pauses atom and tagged-tuple notifications only while degraded" do
      socket = socket(View, nil)
      assert {:cont, _socket} = AdaptiveLiveView.__handle_info__({:post_changed, 1}, socket)

      {:halt, socket} =
        AdaptiveLiveView.__handle_info__({Governor, budget("degraded", 10)}, socket)

      assert AdaptiveLiveView.mode(socket) == :degraded
      assert socket.assigns.adaptive_budget.mode == "degraded"
      assert [["adaptive:capacity", %{mode: "degraded"}]] = push_events(socket)

      {:halt, socket} = AdaptiveLiveView.__handle_info__({:post_changed, 1}, socket)
      {:halt, socket} = AdaptiveLiveView.__handle_info__({:post_changed, 1}, socket)
      {:halt, socket} = AdaptiveLiveView.__handle_info__(:profile_changed, socket)
      # Other messages are held for coalescing while degraded (next test).
      assert {:halt, held} = AdaptiveLiveView.__handle_info__({:other, 1}, socket)
      assert private(held).inbox == [{:other, 1}]

      assert private(socket).pending == MapSet.new([{:post_changed, 1}, :profile_changed])
    end

    test "while degraded, identical messages are delivered once and in order" do
      socket = socket(View, nil)

      {:halt, socket} =
        AdaptiveLiveView.__handle_info__({Governor, budget("degraded", 10)}, socket)

      socket =
        Enum.reduce([{:a, 1}, {:b, 2}, {:a, 1}, {:c, 3}, {:b, 2}], socket, fn message, socket ->
          {:halt, socket} = AdaptiveLiveView.__handle_info__(message, socket)
          socket
        end)

      ref = private(socket).inbox_flush
      assert is_reference(ref)

      {:halt, socket} =
        AdaptiveLiveView.__handle_info__({AdaptiveLiveView, :flush_inbox, ref}, socket)

      for expected <- [{:a, 1}, {:b, 2}, {:c, 3}] do
        assert_receive ^expected
        assert {:cont, _socket} = AdaptiveLiveView.__handle_info__(expected, socket)
      end

      refute_received {:a, 1}
      refute_received {:b, 2}
    end

    test "in normal mode messages pass straight through" do
      assert {:cont, _socket} = AdaptiveLiveView.__handle_info__({:other, 1}, socket(View, nil))
    end

    test "ignores a stale budget" do
      socket = socket(View, nil)

      {:halt, socket} =
        AdaptiveLiveView.__handle_info__({Governor, budget("degraded", 10)}, socket)

      {:halt, socket} = AdaptiveLiveView.__handle_info__({Governor, budget("normal", 9)}, socket)
      assert AdaptiveLiveView.mode(socket) == :degraded
    end

    test "replays paused notifications through the refresh budget after recovery" do
      fresh_mode(:recovery)
      socket = socket(View, nil)

      {:halt, socket} =
        AdaptiveLiveView.__handle_info__({Governor, budget("degraded", 10)}, socket)

      {:halt, socket} = AdaptiveLiveView.__handle_info__(:profile_changed, socket)

      {:halt, socket} =
        AdaptiveLiveView.__handle_info__({Governor, budget("recovery", 11)}, socket)

      ref = private(socket).flush
      assert is_reference(ref)
      {:halt, socket} = AdaptiveLiveView.__handle_info__(:profile_changed, socket)

      assert {:halt, ^socket} =
               AdaptiveLiveView.__handle_info__(
                 {AdaptiveLiveView, :flush_refresh, make_ref()},
                 socket
               )

      {:halt, socket} =
        AdaptiveLiveView.__handle_info__({AdaptiveLiveView, :flush_refresh, ref}, socket)

      assert_received :profile_changed
      assert private(socket).pending == MapSet.new()
      assert private(socket).flush == nil

      assert {:cont, socket} = AdaptiveLiveView.__handle_info__(:profile_changed, socket)
      assert private(socket).replaying == MapSet.new()
    end

    test "keeps notifications queued while the refresh budget is exhausted" do
      fresh_mode(:recovery)
      await_window_start()
      for _ <- 1..100, do: :ok = Governor.admit_refresh()

      socket = socket(View, nil)

      {:halt, socket} =
        AdaptiveLiveView.__handle_info__({Governor, budget("degraded", 10)}, socket)

      {:halt, socket} = AdaptiveLiveView.__handle_info__(:profile_changed, socket)

      {:halt, socket} =
        AdaptiveLiveView.__handle_info__({Governor, budget("recovery", 11)}, socket)

      {:halt, socket} =
        AdaptiveLiveView.__handle_info__(
          {AdaptiveLiveView, :flush_refresh, private(socket).flush},
          socket
        )

      refute_received :profile_changed
      assert private(socket).pending == MapSet.new([:profile_changed])
      assert is_reference(private(socket).flush)
    end
  end

  describe "automatic root" do
    test "wraps the whole template in the hook root with state, manifest and labels" do
      html = render_root(:show, %{profile: "Ada", version: 3})
      assert html =~ ~s(phx-hook="AdaptiveLiveView")
      assert html =~ ~s(data-adaptive-scope="scope-1")
      assert html =~ "&quot;profile&quot;:&quot;Ada&quot;"
      assert html =~ "data-adaptive-manifest="
      assert html =~ "data-adaptive-labels="
      assert html =~ ~s(<p data-adaptive-text="profile">Ada</p>)
      refute html =~ "phx-update"
    end

    test "leaves actions outside only: untouched" do
      html = render_root(:index, %{profile: "Ada", version: 3})
      refute html =~ "phx-hook"
      assert html =~ ~s(<p data-adaptive-text="profile">Ada</p>)
    end

    test "re-sends the state attribute only when the state assign changed" do
      assigns = root_assigns(:show, %{profile: "Ada", version: 3})
      first = RootView.render(assigns)
      unchanged = RootView.render(%{assigns | __changed__: %{live_action: true}})

      state_index =
        first.dynamic.(true)
        |> Enum.find_index(fn dynamic ->
          (is_list(dynamic) or is_binary(dynamic)) and
            IO.iodata_to_binary(dynamic) =~ "data-adaptive-state="
        end)

      assert is_integer(state_index)
      assert Enum.at(unchanged.dynamic.(true), state_index) == nil
    end

    test "after the first render a state change sends a patch, not the whole state" do
      first = root_assigns(:show, %{profile: "Ada", version: 3})

      next = %{
        first
        | canonical: %{profile: "Grace", version: 4},
          __changed__: %{canonical: %{profile: "Ada", version: 3}}
      }

      dynamics =
        next
        |> RootView.render()
        |> then(& &1.dynamic.(true))
        |> Enum.reject(&is_nil/1)
        |> Enum.filter(&(is_list(&1) or is_binary(&1)))
        |> Enum.map(&IO.iodata_to_binary/1)

      refute Enum.any?(dynamics, &(&1 =~ "data-adaptive-state="))
      [patch] = Enum.filter(dynamics, &(&1 =~ "data-adaptive-patch="))
      assert patch =~ "&quot;from&quot;:3"
      assert patch =~ "&quot;to&quot;:4"
      assert patch =~ "Grace"
      refute patch =~ "Ada"
    end

    test "without versions a state change sends the full state" do
      assert AdaptiveLiveView.Components.patch(%{a: 1}, %{a: 2}) == nil

      assert %{from: 1, to: 2, ops: [_]} =
               AdaptiveLiveView.Components.patch(%{version: 1}, %{version: 2})
    end

    test "requires the state assign when adaptive events are declared" do
      assert_raise ArgumentError, ~r/pass `state: :assign_name`/, fn ->
        Code.compile_string("""
        defmodule AdaptiveLiveViewTest.MissingState do
          use Phoenix.LiveView
          use AdaptiveLiveView, adapter: AdaptiveLiveViewTest.Adapter
          adaptive_event("save", mode: :deferred, projection: :set, field: "profile")
          def render(assigns), do: ~H"<p></p>"
        end
        """)
      end
    end
  end

  describe "adaptive_region" do
    test "renders default labels, merges overrides and can omit text" do
      assert labels(%{})["degraded"] == "Limited"

      overridden = labels(%{degraded: "Degradato", invalid_text: "Testo non valido"})
      assert overridden["degraded"] == "Degradato"
      assert overridden["invalid_text"] == "Testo non valido"
      assert overridden["normal"] == "Online"

      assert labels(false) == %{}
    end
  end

  defp socket(view, live_action) do
    %Phoenix.LiveView.Socket{
      view: view,
      assigns: %{__changed__: %{}, live_action: live_action, actor: "account-7"},
      private: %{
        :live_temp => %{},
        AdaptiveLiveView => %{
          budget: budget("normal", 1),
          pending: MapSet.new(),
          replaying: MapSet.new(),
          flush: nil,
          replays: [],
          inbox: [],
          inbox_flush: nil
        }
      }
    }
  end

  defp private(socket), do: socket.private[AdaptiveLiveView]

  defp root_assigns(live_action, canonical) do
    %{
      __changed__: nil,
      live_action: live_action,
      canonical: canonical,
      adaptive_scope: "scope-1",
      adaptive_budget: nil
    }
  end

  defp render_root(live_action, canonical) do
    root_assigns(live_action, canonical)
    |> RootView.render()
    |> Phoenix.HTML.Safe.to_iodata()
    |> IO.iodata_to_binary()
  end

  defp push_events(socket), do: Phoenix.LiveView.Utils.get_push_events(socket)

  defp budget(mode, revision),
    do: %{mode: mode, limit: 0, retry_after_ms: 0, revision: revision}

  defp sync_params, do: %{"operations" => [operation(1)]}

  defp labels(labels) do
    html =
      AdaptiveLiveView.Components.adaptive_region(%{
        __changed__: nil,
        id: "region",
        view: View,
        scope: "scope",
        state: %{version: 1},
        budget: nil,
        labels: labels,
        rest: %{},
        inner_block: [%{__slot__: :inner_block, inner_block: fn _changed, _arg -> "" end}]
      })
      |> Phoenix.HTML.Safe.to_iodata()
      |> IO.iodata_to_binary()

    [_, encoded] = Regex.run(~r/data-adaptive-labels="([^"]*)"/, html)

    encoded
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&amp;", "&")
    |> JSON.decode!()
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
