defmodule AdaptiveDemo.BoardTest do
  use AdaptiveDemo.DataCase

  alias AdaptiveDemo.Board

  test "a committed message and its deduplication record survive a replay" do
    actor = Board.new_session()
    peer = Board.new_session()
    operation = operation("send_message", "general", "Hello")
    initial_version = Board.state(actor).version

    assert {:committed, nil} = Board.apply_operation(actor, operation)
    assert {:committed, nil} = Board.apply_operation(actor, operation)

    modified = %{operation | payload: %{"value" => "Reused operation ID"}}
    assert {:conflict, "operation_id_reused"} = Board.apply_operation(actor, modified)

    assert %{version: version, messages: [%{id: id, value: "Hello"}]} = Board.state(actor)
    assert id == operation.op_id
    assert version == initial_version + 1
    assert %{messages: [%{value: "Hello"}]} = Board.state(peer)
  end

  test "validates the target and holds a stable rejection across retries" do
    actor = Board.new_session()
    operation = operation("save_profile", "another-user", "Wrong profile")

    assert {:rejected, "invalid_target_or_payload"} = Board.apply_operation(actor, operation)
    assert {:rejected, "invalid_target_or_payload"} = Board.apply_operation(actor, operation)
    assert %{profile: "Guest"} = Board.state(actor)
  end

  test "rolls back the canonical edit when the deduplication insert fails" do
    actor = Board.new_session()
    initial_version = Board.state(actor).version
    operation = operation("save_profile", "default", "After retry")

    Repo.query!("""
    CREATE TEMP TRIGGER fail_demo_operation BEFORE INSERT ON demo_operations
    BEGIN SELECT RAISE(ABORT, 'forced ledger failure'); END
    """)

    assert_raise Exqlite.Error, ~r/forced ledger failure/, fn ->
      Board.apply_operation(actor, operation)
    end

    assert %{version: ^initial_version, profile: "Guest"} = Board.state(actor)

    Repo.query!("DROP TRIGGER fail_demo_operation")
    assert {:committed, nil} = Board.apply_operation(actor, operation)
    assert %{profile: "After retry"} = Board.state(actor)
  end

  test "keeps profile and like private and rejects an operation from an old session" do
    actor = Board.new_session()

    assert {:committed, nil} =
             Board.apply_operation(actor, operation("save_profile", "default", "Alice"))

    assert {:committed, nil} =
             Board.apply_operation(actor, operation("set_like", "default", true))

    assert %{profile: "Alice", liked: true} = Board.state(actor)

    replacement = Board.new_session(actor)
    assert %{profile: "Guest", liked: false} = Board.state(replacement)

    assert {:rejected, "session_expired"} =
             Board.apply_operation(actor, operation("send_message", "general", "After logout"))

    assert %{messages: []} = Board.state(replacement)
  end

  defp operation(action, target, value) do
    %{
      op_id: Ecto.UUID.generate(),
      action: action,
      target_id: target,
      payload: %{"value" => value},
      base_version: 0,
      schema_version: 1
    }
  end
end
