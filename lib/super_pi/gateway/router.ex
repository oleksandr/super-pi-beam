defmodule SuperPi.Gateway.Router do
  @moduledoc """
  OpenAI-Compatible Upstream Inference HTTP Router (`REQ-GATEWAY-01`, `REQ-GATEWAY-02`).
  Allows OpenCode, Cursor, Aider, LibreChat, and other AI clients to treat Super-Pi-BEAM
  as an upstream inference provider and agent runtime.
  """

  use Plug.Router
  use Plug.ErrorHandler
  import Plug.Conn
  require Logger

  alias SuperPi.AI.GeminiClient
  alias SuperPi.AI.Provider
  alias SuperPi.AI.Providers
  alias SuperPi.Auth
  alias SuperPi.Clock
  alias SuperPi.Cluster
  alias SuperPi.Conversation.Locator
  alias SuperPi.Conversation.Machine
  alias SuperPi.Drain
  alias SuperPi.Durable.Doc
  alias SuperPi.Durable.Schemas.Conversation
  alias SuperPi.Durable.Storage
  alias SuperPi.Event
  alias SuperPi.Event.Renderer
  alias SuperPi.ExecutionMode
  alias SuperPi.Gateway.Sessions
  alias SuperPi.Harness
  alias SuperPi.Harness.Defaults, as: HarnessDefaults
  alias SuperPi.Id
  alias SuperPi.Plugins.Permissions
  alias SuperPi.Repo
  alias SuperPi.SessionModes
  alias SuperPi.Telemetry
  alias SuperPi.Triggers

  @session_lock_retries_max 50
  @sync_turn_timeout_ms 120_000
  @stream_turn_timeout_ms 300_000
  @title_chars_max 60
  @idempotency_key_chars_max 255

  plug(Plug.Logger, log: :debug)
  plug(:match)
  plug(:trace_request)
  plug(:authenticate)
  plug(:reject_when_draining)
  plug(:webhook_trigger)

  plug(Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: JSON
  )

  plug(:dispatch)

  def call(conn, opts) do
    super(conn, opts)
  rescue
    e in Plug.Parsers.ParseError ->
      send_error(
        conn,
        400,
        "invalid_request_error",
        "parse_error",
        "Bad Request: #{Exception.message(e)}"
      )

    e in Plug.Conn.WrapperError ->
      send_error(
        conn,
        400,
        "invalid_request_error",
        "invalid_request",
        "Bad Request: #{Exception.message(e)}"
      )
  end

  @impl Plug.ErrorHandler
  def handle_errors(conn, %{kind: kind, reason: reason, stack: _stack}) do
    message = format_error_reason(kind, reason)
    send_error(conn, 400, "invalid_request_error", "invalid_request", "Bad Request: #{message}")
  end

  get "/" do
    send_json(conn, 200, %{
      "status" => "ok",
      "app" => "super-pi-beam",
      "version" => "0.3.0",
      "description" => "Super-Pi-BEAM OpenAI-Compatible Upstream Inference Gateway"
    })
  end

  # Prometheus text format. Behind the same authentication as the API.
  get "/metrics" do
    conn
    |> put_resp_content_type("text/plain; version=0.0.4")
    |> send_resp(200, Telemetry.scrape())
  end

  # Cluster members and where the conversation machines run. Behind the same authentication as the API.
  get "/cluster" do
    status = Cluster.status()
    names = fn nodes -> Enum.map(nodes, &Atom.to_string/1) end

    send_json(conn, 200, %{
      "self" => Atom.to_string(status.self),
      "strategy" => Atom.to_string(status.strategy),
      "connected_nodes" => names.(status.connected_nodes),
      "registry_members" => names.(status.registry_members),
      "supervisor_members" => names.(status.supervisor_members),
      "machines_per_node" =>
        Map.new(status.machines_per_node, fn {n, c} -> {Atom.to_string(n), c} end),
      "machine_count" => status.machine_count,
      "machine_supervision" => Atom.to_string(status.machine_supervision),
      "accepting" => status.accepting?,
      "db_adapter" => inspect(status.db_adapter)
    })
  end

  # Readiness: 503 while the node drains (SIGTERM), so a load balancer stops sending it traffic.
  get "/ready" do
    if Drain.accepting?(),
      do: send_json(conn, 200, %{"status" => "ready"}),
      else: send_json(conn, 503, %{"status" => "shutting_down"})
  end

  get "/health" do
    send_json(conn, 200, %{"status" => "healthy"})
  end

  # MCP over Streamable HTTP. Authentication, tracing and error handling above apply to it.
  forward("/mcp", to: SuperPi.MCP.HTTPPlug)

  get "/v1/models" do
    now = Clock.system_seconds()

    models =
      Harness.list()
      |> Enum.map(fn mod ->
        %{
          "id" => mod.id(),
          "object" => "model",
          "created" => now,
          "owned_by" => "super-pi",
          "permission" => [],
          "root" => mod.id(),
          "parent" => nil,
          "description" => mod.description(),
          "capabilities" => Harness.capabilities(mod)
        }
      end)

    # Models that a configured provider serves are passed through, so they are valid `model` values.
    provider_models =
      Providers.catalog()
      |> Enum.filter(& &1["available"])
      |> Enum.map(fn m ->
        %{
          "id" => m["id"],
          "object" => "model",
          "created" => now,
          "owned_by" => m["provider"],
          "permission" => [],
          "root" => m["id"],
          "parent" => nil,
          "description" => m["label"]
        }
      end)

    send_json(conn, 200, %{"object" => "list", "data" => models ++ provider_models})
  end

  post "/v1/chat/completions" do
    params = conn.body_params

    with :ok <- validate_chat_params(params),
         :ok <- validate_model(params) do
      dispatch_chat_completion(conn, params)
    else
      {:error, status, code, msg} ->
        send_error(conn, status, "invalid_request_error", code, msg)

      {:error, status, msg} ->
        send_error(conn, status, "invalid_request_error", "invalid_params", msg)
    end
  end

  # AG-UI streams (`SuperPi.Gateway.AGUI`). They share this router's authentication and drain plugs.
  forward("/agui/v1", to: SuperPi.Gateway.AGUI)

  match _ do
    send_error(
      conn,
      404,
      "invalid_request_error",
      "not_found",
      "Endpoint not found: #{conn.request_path}"
    )
  end

  @doc false
  def ensure_session_cache!, do: :ok

  # --- Chat Completion Dispatch ---

  defp dispatch_chat_completion(conn, %{"model" => model, "messages" => messages} = params)
       when is_binary(model) and is_list(messages) do
    stream? = Map.get(params, "stream") == true

    # Auxiliary background calls (e.g. OpenCode title generation) are handled
    # ephemerally so they never corrupt the session's active system prompt or profile.
    if title_request?(messages) do
      handle_title_generation(conn, messages, model, stream?)
    else
      execute_chat_completion(conn, params, model, messages, stream?)
    end
  end

  defp execute_chat_completion(conn, params, model, messages, stream?) do
    harness = resolve_harness(model)
    requested_mode = requested_mode(conn, params)

    Logger.debug(
      "[Gateway] 📥 Received POST /v1/chat/completions | model: #{model} (harness: #{harness.id()}) | stream: #{stream?} | messages: #{length(messages)}"
    )

    # 1. Resolve or create durable conversation
    {conv_id, new_session?} = resolve_conversation(conn, params)

    # 2. Extract system prompt and configure agent profile via resolved harness
    agent_cfg = build_agent_config(harness, model, messages, requested_mode)

    configure_conversation_agent(
      conv_id,
      new_session?,
      agent_cfg,
      messages,
      model,
      requested_mode
    )

    # 3. Extract the active user prompt
    user_prompt = extract_last_user_prompt(messages)
    Logger.debug("[Gateway] 💬 Active prompt for ##{conv_id}")

    # 4. Start or update conversation machine with harness extensions
    extensions = Harness.remote_extensions(harness)
    pid = Locator.ensure_started!(conv_id, extensions, set_extensions: true)

    # 5. Handle Streaming vs Non-Streaming
    request_id = idempotency_key(conn)

    if stream? do
      handle_streaming_completion(conn, conv_id, pid, user_prompt, model, request_id)
    else
      handle_sync_completion(conn, conv_id, pid, user_prompt, model, request_id)
    end
  end

  defp resolve_harness(model) when is_binary(model) do
    if Harness.harness?(model), do: Harness.resolve(model), else: Harness.default()
  end

  defp build_agent_config(harness, model, messages, requested_mode) do
    [
      system_sections: extract_system_sections(messages),
      mode: Permissions.remote_mode(requested_mode)
    ]
    |> maybe_put_model_opt(model)
    |> harness.agent_defaults()
    |> Permissions.apply_remote_mode(requested_mode)
  end

  defp maybe_put_model_opt(opts, model) when is_list(opts) and is_binary(model) do
    if Harness.harness?(model), do: opts, else: Keyword.put(opts, :model, model)
  end

  defp configure_conversation_agent(conv_id, true, agent_cfg, messages, _model, _requested_mode) do
    Storage.configure_agent!(conv_id, agent_cfg)
    seed_prior_messages(conv_id, messages)
  end

  defp configure_conversation_agent(conv_id, false, agent_cfg, _messages, model, requested_mode) do
    current_agent = Doc.snapshot("conversation", conv_id, "pi.agent") || %{}
    attach_existing(conv_id, current_agent, agent_cfg, model, requested_mode)
  end

  # --- Internal Helpers ---

  # A request on an existing conversation never resets what the session already chose: the keys
  # that `SessionModes.state/1` owns (profile, tool policy, mode) stay as they are. Every remote
  # attach applies the remote ceiling, because a conversation from the CLI or RPC may carry a
  # higher `maxExecutionMode`. A named mode goes through `SessionModes.select/2`.
  defp attach_existing(conv_id, current_agent, agent_cfg, model, requested_mode)
       when is_map(current_agent) and is_map(agent_cfg) do
    # `maxExecutionMode` is set below from the stored value, so a request cannot raise a lower one.
    agent_cfg =
      agent_cfg
      |> Map.drop(Map.keys(SessionModes.state(agent_cfg)))
      |> Map.drop(Map.keys(SessionModes.state(current_agent)))
      |> Map.delete("maxExecutionMode")

    if Map.get(current_agent, "model") != Map.get(agent_cfg, "model") or Harness.harness?(model) do
      Storage.configure_agent!(conv_id, Map.merge(current_agent, agent_cfg))
    end

    agent = Doc.snapshot("conversation", conv_id, "pi.agent") || current_agent
    ceiling = Permissions.remote_mode("auto")
    capped = SessionModes.with_ceiling(agent, ceiling)

    capped =
      case select_requested_mode(capped, requested_mode) do
        {:ok, selected} -> selected
        :error -> capped
      end

    changes =
      capped
      |> SessionModes.state()
      |> Map.put("maxExecutionMode", capped["maxExecutionMode"])

    # A nil change deletes the key, so compare by lookup to skip a write that changes nothing.
    if Enum.any?(changes, fn {key, value} -> Map.get(agent, key) != value end),
      do: Storage.configure_agent!(conv_id, changes)
  end

  defp select_requested_mode(agent, requested) when is_map(agent) do
    if ExecutionMode.normalize(requested) do
      case SessionModes.select(agent, Permissions.remote_mode(requested)) do
        {:ok, selected} ->
          {:ok, selected}

        {:error, reason} ->
          Logger.warning("[Gateway] Requested mode ignored: #{reason}")
          :error
      end
    else
      :error
    end
  end

  # The optional `Idempotency-Key` header. A retry with the same key starts no second turn
  # (`SuperPi.Conversation.Machine.submit/3`). No key, no idempotency.
  defp idempotency_key(conn) do
    case non_empty_req_header(conn, "idempotency-key") do
      nil -> nil
      key -> String.slice(key, 0, @idempotency_key_chars_max)
    end
  end

  # Mode that the caller asks for: `x-super-pi-mode` header or `execution_mode` body field.
  defp requested_mode(conn, params) when is_map(params) do
    case Plug.Conn.get_req_header(conn, "x-super-pi-mode") do
      [mode | _] -> mode
      [] -> Map.get(params, "execution_mode")
    end
  end

  defp non_empty_req_header(conn, header_name) when is_binary(header_name) do
    case get_req_header(conn, header_name) do
      [value | _] when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp validate_chat_params(params) when is_map(params) do
    model = Map.get(params, "model")
    messages = Map.get(params, "messages")

    cond do
      is_nil(model) or not is_binary(model) or model == "" ->
        {:error, 400, "Parameter 'model' is required and must be a string"}

      is_nil(messages) or not is_list(messages) ->
        {:error, 400, "Parameter 'messages' is required and must be an array"}

      not Enum.all?(messages, &is_map/1) ->
        {:error, 400, "Each item in 'messages' must be an object"}

      bad_id = invalid_tool_call_arguments(messages) ->
        {:error, 400, "invalid_tool_call_arguments",
         "messages[].tool_calls[].function.arguments of tool call '#{bad_id}' is not a JSON object string"}

      true ->
        :ok
    end
  end

  defp validate_chat_params(_), do: {:error, 400, "Request body must be a JSON object"}

  # The id of the first assistant tool call whose arguments do not decode to a JSON object, or nil.
  defp invalid_tool_call_arguments(messages) when is_list(messages) do
    Enum.find_value(messages, &first_invalid_tool_call_id/1)
  end

  defp first_invalid_tool_call_id(%{"role" => "assistant", "tool_calls" => calls})
       when is_list(calls) do
    Enum.find_value(calls, &invalid_tool_call_id/1)
  end

  defp first_invalid_tool_call_id(_msg), do: nil

  defp invalid_tool_call_id(tc) when is_map(tc) do
    args = get_in(tc, ["function", "arguments"])

    if match?({:ok, _}, decode_tool_arguments(args)),
      do: nil,
      else: Map.get(tc, "id") || "unknown"
  end

  defp invalid_tool_call_id(_tc), do: "unknown"

  # OpenAI sends tool call arguments as a JSON string. Stored arguments are always a map.
  defp decode_tool_arguments(args) when is_map(args), do: {:ok, args}
  defp decode_tool_arguments(nil), do: {:ok, %{}}

  defp decode_tool_arguments(args) when is_binary(args) do
    if String.trim(args) == "" do
      {:ok, %{}}
    else
      case JSON.decode(args) do
        {:ok, %{} = decoded} -> {:ok, decoded}
        _ -> :error
      end
    end
  end

  defp decode_tool_arguments(_), do: :error

  defp send_json(conn, status, data) when is_integer(status) do
    conn
    |> put_resp_header("content-type", "application/json")
    |> send_resp(status, JSON.encode!(data))
  end

  defp send_error(conn, status, type, code, message)
       when is_integer(status) and is_binary(type) and is_binary(code) and is_binary(message) do
    send_json(conn, status, %{
      "error" => %{
        "message" => message,
        "type" => type,
        "code" => code
      }
    })
  end

  defp format_error_reason(:error, reason) when is_exception(reason) do
    Exception.message(reason)
  end

  defp format_error_reason(_kind, reason) when is_binary(reason), do: reason
  defp format_error_reason(_kind, reason), do: inspect(reason)

  # --- Ephemeral Title Generation ---

  defp title_request?(messages) when is_list(messages) do
    Enum.any?(messages, fn m ->
      Map.get(m, "role") == "system" and
        m
        |> Map.get("content", "")
        |> extract_content_text()
        |> String.downcase()
        |> String.trim()
        |> String.starts_with?("you are a title generator")
    end)
  end

  defp handle_title_generation(conn, messages, model, stream?)
       when is_list(messages) and is_binary(model) and is_boolean(stream?) do
    cmpl_id = "chatcmpl-title-" <> Id.uuid7()
    created = Clock.system_seconds()
    title_text = generate_title_text(messages)

    if stream? do
      send_title_stream(conn, cmpl_id, created, model, title_text)
    else
      resp = build_completion_response(cmpl_id, created, model, title_text, {0, 0})
      send_json(conn, 200, resp)
    end
  end

  defp generate_title_text(messages) when is_list(messages) do
    if GeminiClient.configured?() do
      payload = %{
        model: HarnessDefaults.default_model(),
        messages: [%{"role" => "user", "content" => title_user_prompt(messages)}],
        system_sections: extract_system_sections(messages)
      }

      case GeminiClient.generate(payload) do
        {:ok, %{"content" => content}} when is_list(content) -> parse_title_response(content)
        _ -> "Chat Session"
      end
    else
      "Chat Session"
    end
  end

  defp title_user_prompt(messages) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find_value(&user_message_text/1)
    |> Kernel.||("Conversation Title")
  end

  defp user_message_text(%{"role" => "user"} = msg) do
    extract_content_text(Map.get(msg, "content", ""))
  end

  defp user_message_text(_), do: nil

  defp parse_title_response(content) when is_list(content) do
    content
    |> Enum.find_value(&extract_text_block/1)
    |> format_title_text()
  end

  defp extract_text_block(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp extract_text_block(%{"text" => text}) when is_binary(text), do: text
  defp extract_text_block(_), do: nil

  defp format_title_text(nil), do: "Chat Session"

  defp format_title_text(text) when is_binary(text) do
    text
    |> String.trim()
    |> String.trim("\"")
    |> String.slice(0, @title_chars_max)
  end

  defp send_title_stream(conn, cmpl_id, created, model, title_text) do
    conn = init_sse_conn(conn)
    chunks = build_title_stream_chunks(cmpl_id, created, model, title_text)

    case send_chunks(conn, chunks) do
      {:ok, updated_conn} -> send_sse_done(updated_conn)
      :error -> conn
    end
  end

  defp build_title_stream_chunks(cmpl_id, created, model, title_text) do
    usage_map = %{"prompt_tokens" => 0, "completion_tokens" => 0, "total_tokens" => 0}

    [
      title_chunk(cmpl_id, created, model, [
        %{
          "index" => 0,
          "delta" => %{"role" => "assistant", "content" => ""},
          "finish_reason" => nil
        }
      ]),
      title_chunk(cmpl_id, created, model, [
        %{"index" => 0, "delta" => %{"content" => title_text}, "finish_reason" => nil}
      ]),
      title_chunk(cmpl_id, created, model, [
        %{"index" => 0, "delta" => %{}, "finish_reason" => "stop"}
      ]),
      Map.put(title_chunk(cmpl_id, created, model, []), "usage", usage_map)
    ]
  end

  defp title_chunk(cmpl_id, created, model, choices) do
    %{
      "id" => cmpl_id,
      "object" => "chat.completion.chunk",
      "created" => created,
      "model" => model,
      "choices" => choices
    }
  end

  # --- Request Pipeline Plugs ---

  # A draining node takes no new turns. The client retries and reaches another node.
  defp reject_when_draining(
         %Plug.Conn{method: "POST", request_path: "/v1/chat/completions"} = conn,
         _opts
       ),
       do: drain_gate(conn)

  defp reject_when_draining(
         %Plug.Conn{method: "POST", path_info: ["v1", "triggers", _]} = conn,
         _opts
       ),
       do: drain_gate(conn)

  defp reject_when_draining(conn, _opts), do: conn

  defp drain_gate(conn) do
    if Drain.accepting?() do
      conn
    else
      conn
      |> put_resp_header("retry-after", "1")
      |> send_error(
        503,
        "server_error",
        "shutting_down",
        "This node is shutting down. Retry the request."
      )
      |> halt()
    end
  end

  # `POST /v1/triggers/:token` (`SuperPi.Triggers`). It runs before the JSON parser: it reads a
  # capped body of its own, and the token it checks is not the gateway bearer token.
  defp webhook_trigger(
         %Plug.Conn{method: "POST", path_info: ["v1", "triggers", token]} = conn,
         _opts
       ) do
    conn |> Triggers.handle(token) |> halt()
  end

  defp webhook_trigger(conn, _opts), do: conn

  # One span per request. A streamed response ends the span when the headers are sent.
  defp trace_request(conn, _opts) do
    handle =
      Telemetry.start_span("super_pi.gateway.request", %{
        "http.request.method" => conn.method,
        "url.path" => conn.request_path
      })

    register_before_send(conn, fn conn ->
      status = conn.status || 0
      outcome = if status >= 500, do: {:error, "HTTP #{status}"}, else: :ok
      Telemetry.stop_span(handle, outcome, %{"http.response.status_code" => status})
      conn
    end)
  end

  # A model is a harness id (a virtual model that selects an agent persona) or a name that
  # a registered provider serves (passed through to that provider). Anything else is a
  # client error, as in other OpenAI-compatible gateways, so a typo never silently runs
  # some other model. Auxiliary title requests are not checked.
  defp validate_model(%{"model" => model, "messages" => messages})
       when is_binary(model) and is_list(messages) do
    cond do
      title_request?(messages) -> :ok
      Harness.harness?(model) -> :ok
      true -> resolve_provider_model(model)
    end
  end

  defp validate_model(_params), do: :ok

  defp resolve_provider_model(model) when is_binary(model) do
    case Providers.resolve(model) do
      {:ok, _provider, _model} ->
        :ok

      {:error, {:no_provider, _}} ->
        {:error, 404, "model_not_found",
         "The model `#{model}` does not exist or no provider serves it. List models with GET /v1/models."}

      {:error, {:not_configured, provider}} ->
        {:error, 503, "provider_not_configured",
         "Provider `#{provider}` is not configured for model `#{model}` (missing API key or settings)."}
    end
  end

  # `/` and `/health` stay open so probes work. Everything else needs a configured token
  # (`SuperPi.Auth`). With no tokens configured the gateway is open, which is safe only on
  # loopback; `SuperPi.Gateway.Server` refuses a non-loopback bind without a token.
  defp authenticate(%Plug.Conn{request_path: path} = conn, _opts)
       when path in ["/", "/health", "/ready"] do
    assign(conn, :principal, Auth.anonymous())
  end

  # A webhook trigger carries its own per-trigger secret, not the gateway token.
  defp authenticate(%Plug.Conn{method: "POST", path_info: ["v1", "triggers", _]} = conn, _opts) do
    assign(conn, :principal, Auth.anonymous())
  end

  defp authenticate(conn, _opts) do
    token =
      case get_req_header(conn, "authorization") do
        [header | _] -> Auth.bearer_token(header)
        _ -> nil
      end

    case Auth.authenticate(token) do
      {:ok, principal} ->
        assign(conn, :principal, principal)

      :error ->
        conn
        |> put_resp_header("www-authenticate", "Bearer")
        |> send_error(
          401,
          "invalid_request_error",
          "invalid_api_key",
          "Invalid or missing API key. Send `Authorization: Bearer <key>`."
        )
        |> halt()
    end
  end

  # --- Conversation & Session Resolution ---

  defp new_conversation(principal) do
    Storage.create_conversation!(agent: %{}, owner: principal)
  end

  defp resolve_conversation(conn, params) when is_map(params) do
    principal = conn.assigns[:principal] || Auth.anonymous()
    session_id = extract_session_id(conn, params)
    header_conv_id = extract_conversation_id(conn, params)

    cond do
      session_id != nil -> resolve_session_conversation(principal, session_id)
      header_conv_id != nil -> resolve_existing_conversation(principal, header_conv_id)
      true -> create_new_conversation(principal)
    end
  end

  defp extract_session_id(conn, params) when is_map(params) do
    non_empty_req_header(conn, "x-session-id") ||
      non_empty_req_header(conn, "session-id") ||
      Map.get(params, "session_id")
  end

  defp extract_conversation_id(conn, params) when is_map(params) do
    non_empty_req_header(conn, "x-conversation-id") || Map.get(params, "conversation_id")
  end

  defp resolve_session_conversation(principal, session_id) do
    # Sessions are per principal: two clients that pick the same id do not share a conversation.
    # Stored in the database (`SuperPi.Gateway.Sessions`): survives a restart and is shared by
    # every node. The local lock only avoids creating a conversation twice on this node.
    lock_id = {{:gateway_session, {principal, session_id}}, self()}

    case :global.trans(
           lock_id,
           fn -> fetch_or_create_session(principal, session_id) end,
           [node()],
           @session_lock_retries_max
         ) do
      :aborted ->
        raise "Gateway session lock timeout for session '#{session_id}'"

      {conv_id, new?} ->
        {conv_id, new?}
    end
  end

  defp fetch_or_create_session(principal, session_id) do
    {conv_id, new?} =
      Sessions.fetch_or_create(principal, session_id, fn ->
        new_conversation(principal)
      end)

    log_session_mapping(session_id, conv_id, new?)
    {conv_id, new?}
  end

  defp log_session_mapping(session_id, conv_id, true) do
    Logger.info("[Gateway] 🆕 Mapped new session '#{session_id}' to conversation ##{conv_id}")
  end

  defp log_session_mapping(session_id, conv_id, false) do
    Logger.info("[Gateway] 🔗 Mapped session '#{session_id}' to existing conversation ##{conv_id}")
  end

  defp resolve_existing_conversation(principal, raw_conv_id) do
    case Integer.parse(to_string(raw_conv_id)) do
      {int_id, ""} ->
        attach_or_create_conversation(principal, int_id)

      _ ->
        conv = new_conversation(principal)
        {conv.id, true}
    end
  end

  # A conversation owned by another principal is answered like a missing one.
  defp attach_or_create_conversation(principal, int_id) when is_integer(int_id) do
    case Repo.get(Conversation, int_id) do
      %Conversation{} ->
        attach_authorized_conversation(principal, int_id)

      nil ->
        conv = new_conversation(principal)

        Logger.info(
          "[Gateway] 🆕 Created conversation ##{conv.id} (requested ##{int_id} not found)"
        )

        {conv.id, true}
    end
  end

  defp attach_authorized_conversation(principal, int_id) when is_integer(int_id) do
    if Auth.authorized?(int_id, principal) do
      Logger.info("[Gateway] 🔗 Attached to existing conversation ##{int_id}")
      {int_id, false}
    else
      conv = new_conversation(principal)

      Logger.info(
        "[Gateway] 🆕 Created conversation ##{conv.id} (requested ##{int_id} not available)"
      )

      {conv.id, true}
    end
  end

  defp create_new_conversation(principal) do
    conv = new_conversation(principal)
    Logger.info("[Gateway] 🆕 Created new conversation ##{conv.id}")
    {conv.id, true}
  end

  # --- Message Extraction & Seeding ---

  defp extract_system_sections(messages) when is_list(messages) do
    messages
    |> Enum.filter(fn m -> Map.get(m, "role") == "system" end)
    |> Enum.with_index(1)
    |> Enum.map(fn {m, idx} ->
      content = extract_content_text(Map.get(m, "content", ""))
      %{"id" => "system_#{idx}", "content" => content}
    end)
  end

  defp extract_system_sections(_), do: []

  defp seed_prior_messages(conv_id, messages) when is_list(messages) do
    case last_user_message_index(messages) do
      nil ->
        :ok

      skip_idx ->
        messages
        |> Enum.with_index()
        |> Enum.reject(fn {_msg, idx} -> idx == skip_idx end)
        |> Enum.each(fn {msg, _idx} -> seed_prior_message(conv_id, msg) end)
    end
  end

  defp seed_prior_messages(_conv_id, _messages), do: :ok

  defp last_user_message_index(messages) when is_list(messages) do
    case messages |> Enum.reverse() |> Enum.find_index(&(Map.get(&1, "role") == "user")) do
      nil -> nil
      rev_idx -> length(messages) - 1 - rev_idx
    end
  end

  defp seed_prior_message(conv_id, %{"role" => "user"} = msg) do
    content = extract_content_text(Map.get(msg, "content", ""))

    if content != "" do
      Storage.append_entry!(conv_id, "pi.message", %{
        "role" => "user",
        "content" => [%{"type" => "text", "text" => content}]
      })
    end
  end

  defp seed_prior_message(conv_id, %{"role" => "assistant"} = msg) do
    content_blocks =
      msg
      |> Map.get("content")
      |> normalize_assistant_content_blocks()
      |> append_tool_call_blocks(Map.get(msg, "tool_calls"))

    Storage.append_entry!(conv_id, "pi.message", %{
      "role" => "assistant",
      "content" => content_blocks
    })
  end

  defp seed_prior_message(conv_id, %{"role" => "tool"} = msg) do
    Storage.append_entry!(conv_id, "pi.message", %{
      "role" => "tool",
      "tool_call_id" => Map.get(msg, "tool_call_id"),
      "content" => extract_content_text(Map.get(msg, "content", ""))
    })
  end

  defp seed_prior_message(_conv_id, _msg), do: :ok

  defp normalize_assistant_content_blocks(content) when is_list(content), do: content

  defp normalize_assistant_content_blocks(content) when is_binary(content) and content != "" do
    [%{"type" => "text", "text" => content}]
  end

  defp normalize_assistant_content_blocks(_content), do: []

  defp append_tool_call_blocks(content_blocks, tool_calls)
       when is_list(content_blocks) and is_list(tool_calls) do
    tool_blocks = Enum.map(tool_calls, &build_tool_call_block/1)
    content_blocks ++ tool_blocks
  end

  defp append_tool_call_blocks(content_blocks, _tool_calls), do: content_blocks

  defp build_tool_call_block(tc) when is_map(tc) do
    func = Map.get(tc, "function", %{})
    # Checked in `validate_chat_params/1`.
    {:ok, args} = decode_tool_arguments(Map.get(func, "arguments"))

    %{
      "type" => "tool_call",
      "id" => Map.get(tc, "id"),
      "name" => Map.get(func, "name"),
      "arguments" => args
    }
  end

  defp extract_last_user_prompt(messages) when is_list(messages) do
    last_user =
      messages
      |> Enum.reverse()
      |> Enum.find(fn m -> Map.get(m, "role") == "user" end)

    case last_user do
      nil -> "Hello"
      %{} = m -> extract_content_text(Map.get(m, "content", "Hello"))
    end
  end

  defp extract_last_user_prompt(_), do: "Hello"

  defp extract_content_text(content) when is_binary(content), do: content

  defp extract_content_text(content) when is_list(content) do
    Enum.map_join(content, "\n", &content_part_to_text/1)
  end

  defp extract_content_text(_), do: ""

  # --- Non-Streaming Execution ---

  defp handle_sync_completion(conn, conv_id, pid, user_prompt, model, request_id) do
    case Machine.safe_submit(pid, user_prompt,
           mode: :queue,
           timeout: @sync_turn_timeout_ms,
           request_id: request_id,
           otel_ctx: Telemetry.current_ctx()
         ) do
      {:ok, assistant_msg} ->
        cmpl_id = "chatcmpl-" <> Id.uuid7()
        created = Clock.system_seconds()
        reply_text = extract_reply_text(assistant_msg)
        usage = resolve_sync_usage(conv_id, assistant_msg)
        resp = build_completion_response(cmpl_id, created, model, reply_text, usage)
        send_json(conn, 200, resp)

      {:error, reason} ->
        send_error(
          conn,
          500,
          "server_error",
          "execution_error",
          "Agent execution failed: #{Provider.format_error(reason)}"
        )
    end
  end

  defp extract_reply_text(:handled_by_extension), do: ""
  defp extract_reply_text(assistant_msg), do: extract_assistant_msg_text(assistant_msg)

  defp resolve_sync_usage(conv_id, assistant_msg) do
    usage = if is_map(assistant_msg), do: Map.get(assistant_msg, "usage", %{}), else: %{}
    in_tok = usage_token_count(usage, "input_tokens", :input_tokens)
    out_tok = usage_token_count(usage, "output_tokens", :output_tokens)

    if in_tok > 0 or out_tok > 0 do
      {in_tok, out_tok}
    else
      snap = Doc.snapshot("conversation", conv_id, "pi.usage") || %{}
      {Map.get(snap, "inputTokens", 0), Map.get(snap, "outputTokens", 0)}
    end
  end

  defp usage_token_count(usage, string_key, atom_key) when is_map(usage) do
    Map.get(usage, string_key, 0) || Map.get(usage, atom_key, 0) || 0
  end

  defp usage_token_count(_usage, _string_key, _atom_key), do: 0

  defp build_completion_response(cmpl_id, created, model, reply_text, {prompt_tok, comp_tok}) do
    %{
      "id" => cmpl_id,
      "object" => "chat.completion",
      "created" => created,
      "model" => model,
      "choices" => [
        %{
          "index" => 0,
          "message" => %{"role" => "assistant", "content" => reply_text},
          "finish_reason" => "stop"
        }
      ],
      "usage" => %{
        "prompt_tokens" => prompt_tok,
        "completion_tokens" => comp_tok,
        "total_tokens" => prompt_tok + comp_tok
      }
    }
  end

  # --- Streaming Execution (Server-Sent Events) ---

  defp handle_streaming_completion(conn, conv_id, pid, user_prompt, model, request_id) do
    cmpl_id = "chatcmpl-" <> Id.uuid7()
    created = Clock.system_seconds()

    # Ensure any prior subscription from keep-alive connection reuse is completely purged
    Event.unsubscribe(conv_id)
    flush_stale_mailbox(conv_id)
    Event.subscribe(conv_id)

    # The request span ends when the headers are sent, so capture its context first: the turn
    # span must be its child.
    otel_ctx = Telemetry.current_ctx()

    conn = init_sse_conn(conn)
    rstate = Renderer.OpenAI.init(id: cmpl_id, created: created, model: model)
    first_chunk = Renderer.OpenAI.role_chunk(rstate)

    case send_chunks(conn, [first_chunk]) do
      {:ok, conn} ->
        # Launch turn asynchronously
        task =
          Task.Supervisor.async_nolink(SuperPi.ToolTaskSupervisor, fn ->
            Machine.safe_submit(pid, user_prompt,
              mode: :queue,
              timeout: @stream_turn_timeout_ms,
              otel_ctx: otel_ctx,
              request_id: request_id
            )
          end)

        try do
          deadline_ms = SuperPi.Clock.monotonic_ms() + @stream_turn_timeout_ms
          stream_sse_loop(conn, conv_id, task.ref, rstate, pid, deadline_ms)
        after
          # Always unsubscribe immediately so subsequent turns on this connection never multiply deltas
          Event.unsubscribe(conv_id)
          flush_stale_mailbox(conv_id)
        end

      :error ->
        Event.unsubscribe(conv_id)
        flush_stale_mailbox(conv_id)
        conn
    end
  end

  defp init_sse_conn(conn) do
    conn
    |> put_resp_header("content-type", "text/event-stream")
    |> put_resp_header("cache-control", "no-cache")
    |> put_resp_header("connection", "keep-alive")
    |> put_resp_header("x-accel-buffering", "no")
    |> send_chunked(200)
  end

  @drain_steps_max 1_000

  defp flush_stale_mailbox(conv_id), do: flush_stale_mailbox(conv_id, @drain_steps_max)
  defp flush_stale_mailbox(_conv_id, 0), do: :ok

  defp flush_stale_mailbox(conv_id, remaining) do
    receive do
      {:conversation_event, ^conv_id, _} -> flush_stale_mailbox(conv_id, remaining - 1)
      {:conversation_state, ^conv_id, _} -> flush_stale_mailbox(conv_id, remaining - 1)
    after
      0 -> :ok
    end
  end

  # Events become chunks through `SuperPi.Event.Renderer.OpenAI`. A write error means the client left,
  # so the turn is cancelled (TCP is the backpressure).
  defp stream_sse_loop(conn, conv_id, task_ref, rstate, pid, deadline_ms) do
    wait_ms = max(deadline_ms - SuperPi.Clock.monotonic_ms(), 0)

    receive do
      {:conversation_event, ^conv_id, %{} = wire} ->
        {chunks, rstate} = Renderer.OpenAI.render(Event.from_wire(wire), rstate)

        case send_chunks(conn, chunks) do
          {:ok, updated_conn} ->
            stream_sse_loop(updated_conn, conv_id, task_ref, rstate, pid, deadline_ms)

          :error ->
            Machine.cancel(pid)
            conn
        end

      {^task_ref, {:ok, _result}} ->
        Process.demonitor(task_ref, [:flush])
        Logger.info("[Gateway] 🏁 Turn ##{conv_id} finished execution, emitting stop chunk")
        drain_and_finish_sse(conn, conv_id, rstate)

      {^task_ref, {:error, reason}} ->
        Process.demonitor(task_ref, [:flush])
        Logger.warning("[Gateway] ⚠️ Turn ##{conv_id} error: #{inspect(reason)}")
        send_sse_turn_error(conn, rstate, "Turn error: #{Provider.format_error(reason)}")

      {:DOWN, ^task_ref, :process, _pid, reason} ->
        Logger.warning("[Gateway] ⚠️ Turn ##{conv_id} worker task terminated: #{inspect(reason)}")
        send_sse_turn_error(conn, rstate, "Worker crashed: #{inspect(reason)}")

      other ->
        Logger.debug("[Gateway] SSE loop ignoring unexpected message: #{inspect(other)}")
        stream_sse_loop(conn, conv_id, task_ref, rstate, pid, deadline_ms)
    after
      wait_ms ->
        Logger.warning("[Gateway] ⏱️ Turn ##{conv_id} hit 300s timeout, closing SSE stream")
        drain_and_finish_sse(conn, conv_id, rstate)
    end
  end

  defp send_sse_turn_error(conn, rstate, message) when is_binary(message) do
    err_chunk =
      Map.put(Renderer.OpenAI.finish_chunk(rstate, "error"), "error", %{
        "message" => message,
        "type" => "turn_error"
      })

    case send_chunks(conn, [err_chunk]) do
      {:ok, updated_conn} -> send_sse_done(updated_conn)
      :error -> conn
    end
  end

  defp drain_and_finish_sse(conn, conv_id, rstate) do
    # Drain any remaining deltas in mailbox
    conn = drain_mailbox_deltas(conn, conv_id, rstate)

    snap = Doc.snapshot("conversation", conv_id, "pi.usage") || %{}
    prompt_tok = Map.get(snap, "lastTurnInputTokens", 0)
    comp_tok = Map.get(snap, "lastTurnOutputTokens", 0)

    usage_map = %{
      "prompt_tokens" => prompt_tok,
      "completion_tokens" => comp_tok,
      "total_tokens" => prompt_tok + comp_tok
    }

    final_chunks = [
      Renderer.OpenAI.finish_chunk(rstate, "stop"),
      Renderer.OpenAI.usage_chunk(rstate, usage_map)
    ]

    case send_chunks(conn, final_chunks) do
      {:ok, updated_conn} -> send_sse_done(updated_conn)
      :error -> conn
    end
  end

  # After the turn ends, text that is still queued is sent. Other events are dropped.
  defp drain_mailbox_deltas(conn, conv_id, rstate),
    do: drain_mailbox_deltas(conn, conv_id, rstate, @drain_steps_max)

  defp drain_mailbox_deltas(conn, _conv_id, _rstate, 0), do: conn

  defp drain_mailbox_deltas(conn, conv_id, rstate, remaining) do
    receive do
      {:conversation_event, ^conv_id, %{"type" => "text_delta"} = wire} ->
        {chunks, rstate} = Renderer.OpenAI.render(Event.from_wire(wire), rstate)

        case send_chunks(conn, chunks) do
          {:ok, next_conn} -> drain_mailbox_deltas(next_conn, conv_id, rstate, remaining - 1)
          :error -> conn
        end

      {:conversation_event, ^conv_id, _} ->
        drain_mailbox_deltas(conn, conv_id, rstate, remaining - 1)
    after
      0 -> conn
    end
  end

  defp send_chunks(conn, chunks) when is_list(chunks) do
    Enum.reduce_while(chunks, {:ok, conn}, fn obj, {:ok, c} ->
      case chunk(c, "data: " <> JSON.encode!(obj) <> "\n\n") do
        {:ok, next} -> {:cont, {:ok, next}}
        {:error, _} -> {:halt, :error}
      end
    end)
  end

  defp send_sse_done(conn) do
    case chunk(conn, "data: [DONE]\n\n") do
      {:ok, updated_conn} -> updated_conn
      {:error, _} -> conn
    end
  end

  defp extract_assistant_msg_text(%{"content" => blocks}) when is_list(blocks) do
    Enum.map_join(blocks, "", &content_part_to_text/1)
  end

  defp extract_assistant_msg_text(%{content: blocks}) when is_list(blocks) do
    Enum.map_join(blocks, "", &content_part_to_text/1)
  end

  defp extract_assistant_msg_text(msg) when is_binary(msg), do: msg
  defp extract_assistant_msg_text(_), do: ""

  defp content_part_to_text(%{"type" => "text", "text" => text}) when is_binary(text), do: text
  defp content_part_to_text(%{"text" => text}) when is_binary(text), do: text
  defp content_part_to_text(text) when is_binary(text), do: text
  defp content_part_to_text(_), do: ""
end
