# Examples: External JSON-RPC 2.0 Showcase Client (`examples/rpc_showcase_client.exs`)
#
# Run with:
#   mise exec -- mix run examples/rpc_showcase_client.exs
#
# Demonstrates an external client connecting to `SuperPi.RPC.Server` over a TCP socket,
# opening a durable session, subscribing with `K = 2` ack-clocked backpressure (`session.watch`),
# submitting prompts (`session.submit`), acknowledging event batches (`session.ack`),
# inspecting derived context (`session.context`), and forking (`session.fork`).

alias SuperPi.RPC.Server

defmodule RPCShowcaseClient do
  @reply_timeout_ms 15_000

  def send_rpc(sock, id, method, params) do
    payload = JSON.encode!(%{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params})
    :ok = :gen_tcp.send(sock, payload <> "\n")
    await_response(sock, id)
  end

  defp await_response(sock, id) do
    {:ok, line} = :gen_tcp.recv(sock, 0, @reply_timeout_ms)
    msg = JSON.decode!(String.trim(line))

    case msg do
      %{"id" => ^id} ->
        msg

      %{"method" => "session.event", "params" => params} ->
        IO.puts("==> [event batch ##{params["batch_id"]}] #{length(params["events"] || [])} event(s)")
        await_response(sock, id)

      _other ->
        await_response(sock, id)
    end
  end
end

{:ok, server_pid} = Server.start_link(port: 0)
port = Server.port(server_pid)
IO.puts("==> Started SuperPi.RPC.Server on 127.0.0.1:#{port}")

{:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, packet: :line, active: false])

# 1. Open a durable conversation
open_resp = RPCShowcaseClient.send_rpc(sock, 1, "session.open", %{"agent" => %{"model" => "claude-sonnet-4-5"}})
conv_id = open_resp["result"]["conversation_id"]
IO.puts("==> Opened durable conversation ##{conv_id}")

# 2. Watch the conversation (`K = 2` ack-clocked backpressure)
watch_resp = RPCShowcaseClient.send_rpc(sock, 2, "session.watch", %{"conversation_id" => conv_id})
IO.puts("==> Subscribed to session.watch (max_in_flight=#{watch_resp["result"]["max_in_flight"]})")
{:ok, first_event_line} = :gen_tcp.recv(sock, 0, 5_000)
first_event = JSON.decode!(String.trim(first_event_line))
batch_id = first_event["params"]["batch_id"]
IO.puts("==> Received initial session.event batch ##{batch_id}: #{inspect(first_event["params"]["events"])}")

# 3. Acknowledge the batch
ack_resp = RPCShowcaseClient.send_rpc(sock, 3, "session.ack", %{"batch_id" => batch_id})
IO.puts("==> Acknowledged batch ##{ack_resp["result"]["acked"]}")

# 4. Submit a prompt (will return an error if no LLM API key is configured)
submit_resp =
  RPCShowcaseClient.send_rpc(sock, 4, "session.submit", %{
    "conversation_id" => conv_id,
    "text" => "Hello from external showcase client!",
    "mode" => "queue"
  })

case submit_resp do
  %{"result" => result} -> IO.puts("==> Assistant response: #{inspect(result)}")
  %{"error" => error} -> IO.puts("==> Submit returned error: #{inspect(error)}")
end

:gen_tcp.close(sock)
GenServer.stop(server_pid)
