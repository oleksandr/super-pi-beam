defmodule SuperPi.UI.Broker do
  @moduledoc """
  Carries a question from a running turn to a client that can answer it, and the answer back.
  Works across nodes: the machine that asks and the client that answers can be on different nodes.

  A tool (`ask_question`) calls `ask/3`. The broker publishes a `ui_request` event on the
  conversation topic and blocks the caller until a client calls `respond/2`, the conversation is
  cancelled (`cancel_pending/1`), every responder has left, or the timeout passes.

  `ask/4` can publish a `permission_request` event instead of a `ui_request` (`event: :permission_request`).
  Either way, `ui_resolved` follows when the question ends, so a second watcher can dismiss a prompt
  that someone else answered, or that was cancelled or timed out.

  Only a client that has registered with `register_responder/1` can answer. The CLI chat and an RPC
  client that watches a conversation register. The HTTP gateway cannot prompt a user, so with no
  responder `ask/3` returns `{:error, :no_interactive_client}` at once instead of waiting.

  Membership lives in `:pg` process groups (scope `:super_pi_pg`). `:pg` spans the connected nodes
  and drops a process that exits, so no table needs cleaning.

  Pending questions are in memory. If the node that asks stops mid-question, the task engine
  restarts the turn elsewhere and the model asks again. Nothing is answered by default.
  """

  alias SuperPi.Clock

  @scope :super_pi_pg
  @flush_steps_max 1_000
  @timeout_ms_max 86_400_000

  @doc false
  def scope, do: @scope

  @doc false
  def child_spec(_opts), do: %{id: __MODULE__, start: {:pg, :start_link, [@scope]}, type: :worker}

  @doc "Registers the calling process as able to answer questions for `conversation_id`."
  def register_responder(conversation_id) do
    group = {:ui_responder, conversation_id}
    if self() not in :pg.get_local_members(@scope, group), do: :pg.join(@scope, group, self())
    :ok
  end

  @doc "True when at least one live process, on any node, can answer for the conversation."
  def responder?(conversation_id) do
    # `:pg` drops a process that exited a moment after it ends, so skip dead local ones.
    @scope
    |> :pg.get_members({:ui_responder, conversation_id})
    |> Enum.any?(fn pid -> node(pid) != node() or Process.alive?(pid) end)
  end

  @doc """
  Asks `request` (a map such as `%{"kind" => "questionnaire", "questions" => [...]}`) and waits.

  Returns `{:ok, value}`, `{:error, :no_interactive_client}`, `{:error, :cancelled}` or
  `{:error, :timeout}`.

  Options: `event: :permission_request` publishes a `permission_request` event (the request map
  holds its fields, see `SuperPi.Event.permission_request/3`); `turn_id:` sets the turn id of the event.
  """
  def ask(conversation_id, request, timeout, opts \\ []) when is_map(request) do
    opts = Keyword.validate!(opts, [:event, :turn_id])

    if responder?(conversation_id) do
      request_id =
        "ui-#{conversation_id}-" <>
          Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)

      pending = {:ui_pending, request_id}
      asking = {:ui_asking, conversation_id}
      :pg.join(@scope, pending, self())
      :pg.join(@scope, asking, self())
      {monitor, _members} = :pg.monitor(@scope, {:ui_responder, conversation_id})

      event =
        case Keyword.get(opts, :event) do
          :permission_request ->
            SuperPi.Event.permission_request(
              conversation_id,
              Keyword.get(opts, :turn_id),
              Map.put(request, "request_id", request_id)
            )

          _ ->
            SuperPi.Event.ui_request(conversation_id, request_id, request)
        end

      SuperPi.Event.publish(event)

      result =
        try do
          await(request_id, conversation_id, monitor, deadline(timeout))
        after
          :pg.leave(@scope, pending, self())
          :pg.leave(@scope, asking, self())
          :pg.demonitor(@scope, monitor)
          flush(monitor)
        end

      SuperPi.Event.publish(SuperPi.Event.ui_resolved(conversation_id, request_id, outcome(result)))

      result
    else
      {:error, :no_interactive_client}
    end
  end

  defp outcome({:ok, _}), do: "answered"
  defp outcome({:error, reason}), do: to_string(reason)

  defp deadline(:infinity), do: Clock.monotonic_ms() + @timeout_ms_max

  defp deadline(timeout) when is_integer(timeout) and timeout >= 0,
    do: Clock.monotonic_ms() + min(timeout, @timeout_ms_max)

  defp await(request_id, conversation_id, monitor, deadline) do
    wait = max(deadline - Clock.monotonic_ms(), 0)

    receive do
      {:ui_response, ^request_id, {:ok, value}} ->
        {:ok, value}

      {:ui_cancel, ^conversation_id} ->
        {:error, :cancelled}

      # A responder left. If it was the last one, nobody can answer any more.
      {^monitor, :leave, _group, _pids} ->
        if responder?(conversation_id),
          do: await(request_id, conversation_id, monitor, deadline),
          else: {:error, :cancelled}

      {^monitor, :join, _group, _pids} ->
        await(request_id, conversation_id, monitor, deadline)
    after
      wait -> {:error, :timeout}
    end
  end

  defp flush(monitor), do: flush(monitor, @flush_steps_max)
  defp flush(_monitor, 0), do: :ok

  defp flush(monitor, remaining) do
    receive do
      {^monitor, _, _, _} -> flush(monitor, remaining - 1)
    after
      0 -> :ok
    end
  end

  # `:pg` drops an asker that exited a moment after it ends, so skip dead local ones: a request
  # whose asker is down is unknown. A remote asker cannot be checked; `:pg` drops it on `nodedown`.
  defp pending_askers(request_id) do
    @scope
    |> :pg.get_members({:ui_pending, request_id})
    |> Enum.filter(fn pid -> node(pid) != node() or Process.alive?(pid) end)
  end

  @doc "Delivers an answer. `{:error, :unknown_request}` when no question is waiting under that id."
  def respond(request_id, value) do
    case pending_askers(request_id) do
      [pid | _] ->
        send(pid, {:ui_response, request_id, {:ok, value}})
        :ok

      [] ->
        {:error, :unknown_request}
    end
  end

  @doc "The conversation a waiting question belongs to, or `nil`."
  def conversation_of(request_id) when is_binary(request_id) do
    with ["ui", conv, _rest] <- String.split(request_id, "-", parts: 3),
         {id, ""} <- Integer.parse(conv),
         [_ | _] <- pending_askers(request_id) do
      id
    else
      _ -> nil
    end
  end

  def conversation_of(_), do: nil

  @doc "Ends every question that waits on the conversation with `{:error, :cancelled}`."
  def cancel_pending(conversation_id) do
    for pid <- :pg.get_members(@scope, {:ui_asking, conversation_id}) do
      send(pid, {:ui_cancel, conversation_id})
    end

    :ok
  end

  @doc false
  def create_tables, do: :ok
end
