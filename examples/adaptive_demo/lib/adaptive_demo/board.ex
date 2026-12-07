defmodule AdaptiveDemo.Board do
  @moduledoc false

  alias AdaptiveDemo.Repo

  @topic "demo-board"
  @empty %{version: 0, profile: "Guest", liked: false, messages: []}
  @statuses %{"committed" => :committed, "rejected" => :rejected, "conflict" => :conflict}

  def subscribe, do: Phoenix.PubSub.subscribe(AdaptiveDemo.PubSub, @topic)

  def new_session(previous \\ nil) do
    actor = Ecto.UUID.generate()

    {:ok, :ok} =
      Repo.transaction(
        fn ->
          if previous do
            query!("UPDATE demo_sessions SET active = 0 WHERE id = ?", [previous])
          end

          query!("INSERT INTO demo_sessions (id) VALUES (?)", [actor])
          :ok
        end,
        mode: :immediate
      )

    actor
  end

  def authorized?(actor) when is_binary(actor) do
    query!("SELECT 1 FROM demo_sessions WHERE id = ? AND active = 1", [actor]).rows == [[1]]
  end

  def authorized?(_actor), do: false

  def state(actor) do
    {:ok, snapshot} =
      Repo.transaction(fn ->
        case query!("SELECT profile, liked FROM demo_sessions WHERE id = ? AND active = 1", [
               actor
             ]).rows do
          [[profile, liked]] ->
            %{rows: [[version]]} = query!("SELECT version FROM demo_revisions WHERE id = 1")

            %{rows: messages} =
              query!("""
              SELECT actor, op_id, body
              FROM (SELECT * FROM demo_messages ORDER BY id DESC LIMIT 100)
              ORDER BY id
              """)

            %{
              version: version,
              profile: profile,
              liked: liked == 1,
              messages:
                Enum.map(messages, fn [sender, op_id, body] ->
                  id = if sender == actor, do: op_id, else: sender <> ":" <> op_id
                  %{id: id, value: body}
                end)
            }

          [] ->
            @empty
        end
      end)

    snapshot
  end

  def apply_operation(actor, operation) do
    fingerprint =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary(
          {operation.action, operation.target_id, operation.payload, operation.base_version,
           operation.schema_version},
          [:deterministic]
        )
      )

    result =
      Repo.transaction(
        fn ->
          if authorized?(actor) do
            deduplicate(actor, operation, fingerprint)
          else
            {:rejected, "session_expired", false}
          end
        end,
        mode: :immediate
      )

    case result do
      {:ok, {status, reason, changed?}} ->
        if changed?, do: Phoenix.PubSub.broadcast(AdaptiveDemo.PubSub, @topic, :board_changed)
        {status, reason}

      {:error, _reason} ->
        {:retry, "database_unavailable"}
    end
  rescue
    _ in DBConnection.ConnectionError ->
      {:retry, "database_unavailable"}

    error in Exqlite.Error ->
      if error.message in ["database is locked", "database table is locked"] do
        {:retry, "database_unavailable"}
      else
        reraise error, __STACKTRACE__
      end
  end

  defp deduplicate(actor, operation, fingerprint) do
    %{rows: rows} =
      query!(
        "SELECT fingerprint, status, reason FROM demo_operations WHERE actor = ? AND op_id = ?",
        [
          actor,
          operation.op_id
        ]
      )

    case rows do
      [[^fingerprint, status, reason]] ->
        {Map.fetch!(@statuses, status), reason, false}

      [[_fingerprint, _status, _reason]] ->
        {:conflict, "operation_id_reused", false}

      [] ->
        {status, reason} = mutate(actor, operation)
        changed? = status == :committed

        if changed?, do: query!("UPDATE demo_revisions SET version = version + 1 WHERE id = 1")

        query!(
          "INSERT INTO demo_operations (actor, op_id, fingerprint, status, reason) VALUES (?, ?, ?, ?, ?)",
          [actor, operation.op_id, fingerprint, Atom.to_string(status), reason]
        )

        {status, reason, changed?}
    end
  end

  defp mutate(actor, %{
         action: "save_profile",
         target_id: "default",
         payload: %{"value" => value} = payload
       })
       when map_size(payload) == 1 do
    with {:ok, profile} <- text(value, 60) do
      query!("UPDATE demo_sessions SET profile = ? WHERE id = ?", [profile, actor])
      {:committed, nil}
    end
  end

  defp mutate(actor, %{
         action: "set_like",
         target_id: "default",
         payload: %{"value" => desired} = payload
       })
       when is_boolean(desired) and map_size(payload) == 1 do
    query!("UPDATE demo_sessions SET liked = ? WHERE id = ?", [if(desired, do: 1, else: 0), actor])

    {:committed, nil}
  end

  defp mutate(actor, %{
         action: "send_message",
         target_id: "general",
         op_id: op_id,
         payload: %{"value" => value} = payload
       })
       when map_size(payload) == 1 do
    with {:ok, body} <- text(value, 240) do
      query!("INSERT INTO demo_messages (actor, op_id, body) VALUES (?, ?, ?)", [
        actor,
        op_id,
        body
      ])

      {:committed, nil}
    end
  end

  defp mutate(_actor, _operation), do: {:rejected, "invalid_target_or_payload"}

  defp text(value, max_length) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed != "" and length(String.codepoints(trimmed)) <= max_length do
      {:ok, trimmed}
    else
      {:rejected, "invalid_text"}
    end
  end

  defp text(_value, _max_length), do: {:rejected, "invalid_text"}

  defp query!(sql, params \\ []), do: Ecto.Adapters.SQL.query!(Repo, sql, params)
end
