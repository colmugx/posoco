///|
struct DisableRecallHook {}

///|
impl @port.PipelineHook for DisableRecallHook with fn tool_exposure(
  _self,
  definition : @kernel.ToolDef,
) -> @kernel.ToolExposure {
  let name = definition.name.to_string()
  if name == "session_search" || name == "session_read" {
    Disabled
  } else {
    Direct
  }
}

///|
async test "delete_session/evicts_all_stores_context_and_rearms_memory_inbound" {
  let store_a = @test_support.RecordingSessionPort()
  let store_b = @test_support.RecordingSessionPort()
  let mem = MemoryProbe::{ inbound_calls: Ref(0), }
  let obs = @test_support.RecordingObserver()
  let resp_with_usage : @kernel.ModelCallResult = {
    completion: @kernel.Completion(
      content=[Text("first answer")],
      tool_calls=[],
      reasoning=None,
      finish_reason=Stop,
      usage=Some({
        input_tokens: Some(120),
        output_tokens: Some(30),
        total_tokens: Some(150),
        cached_input_tokens: None,
        uncached_input_tokens: None,
      }),
    ),
    processed_messages: [],
  }
  let model = @test_support.ScriptedModel([
    Respond(resp_with_usage),
    Respond(@test_support.tk_stop_response("fresh answer")),
  ])
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="mem", memory=[mem]),
      @test_support.tk_ext(id="io", sessions=[store_a, store_b], observers=[obs]),
    ],
    config=@posoco.agent_config(
      max_tool_rounds=Some(4),
      model_context_window=Some(4096),
    ),
  )
  ignore(agent.run_turn(@test_support.tk_user_msg("hello session"), "s-del"))
  assert_eq(mem.inbound_calls.val, 1)
  assert_true(agent.context_state("s-del") is Some(_))
  let listed_before = agent.list_sessions()
  assert_eq(listed_before.length(), 1)
  assert_eq(listed_before[0].id, "s-del")

  agent.delete_session("s-del")

  assert_false(store_a.store.contains("s-del"))
  assert_false(store_b.store.contains("s-del"))
  assert_true(agent.context_state("s-del") is None)
  assert_eq(agent.list_sessions().length(), 0)
  assert_true(
    obs
    .events()
    .iter()
    .any(fn(e) {
      e is OperationFinalized(operation="delete", outcome="completed", ..)
    }),
  )

  // Re-creating the deleted session id starts from empty and re-runs MemoryPort::inbound.
  ignore(agent.run_turn(@test_support.tk_user_msg("reborn prompt"), "s-del"))
  assert_eq(mem.inbound_calls.val, 2)
  let reloaded = store_a.load("s-del")
  assert_eq(
    reloaded.metadata.get(@types.SESSION_TITLE_METADATA_KEY),
    Some(Json::string("reborn prompt")),
  )
}

///|
async test "delete_session/rejects_busy_empty_id_and_unsupported_store_preserves_state" {
  let gate_model = GateModel::{
    entered: @aqueue.Queue(kind=Unbounded),
    release: @aqueue.Queue(kind=Unbounded),
  }
  let store = @test_support.RecordingSessionPort()
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(gate_model)),
      @test_support.tk_ext(id="io", sessions=[store]),
    ],
    config=@posoco.agent_config(max_tool_rounds=Some(4)),
  )
  @async.with_task_group(async fn(group) {
    let turn_task = group.spawn(async fn() {
      agent.run_turn(@test_support.tk_user_msg("hold"), "busy-del")
    })
    ignore(gate_model.entered.get())
    let busy_res : Result[Unit, @error.AgentError] = Ok(
      agent.delete_session("busy-del"),
    ) catch {
      e => Err(e)
    }
    match busy_res {
      Err(Busy(session~, ..)) => assert_eq(session, "busy-del")
      _ => fail("expected AgentError::Busy during active turn")
    }
    gate_model.release.put(())
    ignore(turn_task.wait())
  })

  let empty_res : Result[Unit, @error.AgentError] = Ok(agent.delete_session("")) catch {
    e => Err(e)
  }
  match empty_res {
    Err(Session(Conflict(_))) => ()
    _ => fail("expected SessionError::Conflict on empty session id")
  }

  // Minimal store without `delete` raises Unsupported and keeps hydrated session intact.
  let min_store = MinimalSaveOnlyStore::new()
  let min_model = @test_support.ScriptedModel([
    Respond(@test_support.tk_stop_response("r1")),
    Respond(@test_support.tk_stop_response("r2")),
  ])
  let min_agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(min_model)),
      @test_support.tk_ext(id="io", sessions=[min_store]),
    ],
    config=@posoco.agent_config(max_tool_rounds=Some(4)),
  )
  ignore(min_agent.run_turn(@test_support.tk_user_msg("keep me"), "min-s"))
  let unsupported : Result[Unit, @error.AgentError] = Ok(
    min_agent.delete_session("min-s"),
  ) catch {
    e => Err(e)
  }
  match unsupported {
    Err(Session(Unsupported(_))) => ()
    _ => fail("expected SessionError::Unsupported from minimal store")
  }
  // Session remains usable after rejected delete.
  ignore(min_agent.run_turn(@test_support.tk_user_msg("next"), "min-s"))
  assert_eq(min_store.data["min-s"].messages.length(), 4)
}

///|
async test "session_recall/gated_by_supports_search_and_runs_search_read_closed_loop" {
  // 1. Default RecordingSessionPort (supports_search == false) mounts no recall tools.
  let plain_store = @test_support.RecordingSessionPort()
  let plain_model = @test_support.ScriptedModel([
    Respond(@test_support.tk_stop_response("ok")),
  ])
  let plain_agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(plain_model)),
      @test_support.tk_ext(id="io", sessions=[plain_store]),
    ],
    config=@posoco.agent_config(max_tool_rounds=Some(4)),
  )
  ignore(plain_agent.run_turn(@test_support.tk_user_msg("hi"), "s0"))
  assert_eq(plain_model.received_tools[0].length(), 0)

  // 2. Search-enabled store exposes session_search + session_read closed loop.
  let store = @test_support.RecordingSessionPort()
  store.enable_search()
  let replica = @test_support.RecordingSessionPort()
  replica.enable_search()
  let long_log = "L".repeat(1600)
  let past_messages : Array[@kernel.Message] = [
    @test_support.tk_user_msg("unrelated greeting"),
    UserMessage(content=[
      Text("oauth refresh token fails with 401"),
      Image(media_type="image/png", data="RAW_BASE64_IMAGE_PAYLOAD"),
    ]),
    AssistantMessage(
      content=[Text("Let me inspect the token endpoint")],
      tool_calls=[
        @kernel.ToolCall::{
          call_id: @kernel.CallId::unchecked("c1"),
          name: @kernel.ToolName::unchecked("bash"),
          arguments: Json::object(
            Map::from_array([("cmd", Json::string("curl -i /oauth/token"))]),
          ),
        },
      ],
      reasoning=Some({ content: "SECRET_CHAIN_OF_THOUGHT", raw: None, }),
      finish_reason=ToolCalls,
    ),
    ToolMessage(
      call_id=@kernel.CallId::unchecked("c1"),
      tool_name=@kernel.ToolName::unchecked("bash"),
      outcome=Success(content=long_log, structured=None),
    ),
    AssistantMessage(
      content=[
        Text("Root cause: clock skew > 60s; pass leeway=30 to verify_jwt."),
      ],
      tool_calls=[],
      reasoning=None,
      finish_reason=Stop,
    ),
  ]
  store.seed("past-oauth", {
    messages: past_messages,
    metadata: Map::from_array([
      (@types.SESSION_TITLE_METADATA_KEY, Json::string("fix oauth 401")),
    ]),
  })
  replica.seed("past-oauth", {
    messages: past_messages,
    metadata: Map::from_array([]),
  })

  let model = @test_support.ScriptedModel([
    Respond(
      @test_support.tk_tool_call_response(
        "session_search",
        "call_search",
        Json::object(
          Map::from_array([("query", Json::string("oauth refresh"))]),
        ),
      ),
    ),
    Respond(
      @test_support.tk_tool_call_response(
        "session_read",
        "call_read",
        Json::object(
          Map::from_array([
            ("session_id", Json::string("past-oauth")),
            ("from_index", Json::number(1.0)),
            ("limit", Json::number(4.0)),
          ]),
        ),
      ),
    ),
    Respond(@test_support.tk_stop_response("Use leeway=30 on verify_jwt.")),
  ])
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", sessions=[store, replica]),
    ],
    config=@posoco.agent_config(max_tool_rounds=Some(6)),
  )

  // Prompt in active session ALSO contains "oauth refresh" — must be excluded!
  let res = agent.run_turn(
    @test_support.tk_user_msg(
      "oauth refresh is failing again, how did we fix it?",
    ),
    "active-session",
  )
  assert_eq(res.tool_results.length(), 2)
  assert_eq(model.received_tools[0].map(fn(t) { t.name.to_string() }), [
    "session_search", "session_read",
  ])
  assert_eq(model.received_tools[0][0].owner.to_string(), "posoco.core")

  // Verify search hit uses primary store only (1 hit, not duplicated by replica) and excludes active-session.
  match res.tool_results[0] {
    Success(content~, ..) => {
      assert_true(
        content.contains("[1] session_id=\"past-oauth\" message_index=1"),
      )
      assert_false(content.contains("[2]"))
      assert_false(content.contains("active-session"))
    }
    other => fail("expected session_search Success, got \{repr(other)}")
  }

  // Verify read slice strips reasoning/base64, truncates oversized tool output, and includes resolution.
  match res.tool_results[1] {
    Success(content~, ..) => {
      assert_true(
        content.contains("Session \"past-oauth\" (messages [1..5) of 5)"),
      )
      assert_true(content.contains("[image:image/png]"))
      assert_false(content.contains("RAW_BASE64_IMAGE_PAYLOAD"))
      assert_false(content.contains("SECRET_CHAIN_OF_THOUGHT"))
      assert_true(content.contains("…[truncated]"))
      assert_true(content.contains("leeway=30"))
    }
    other => fail("expected session_read Success, got \{repr(other)}")
  }
}

///|
async test "session_recall/reads_hydrated_session_guards_self_read_and_respects_governance" {
  let store = @test_support.RecordingSessionPort()
  store.enable_search()
  let model = @test_support.ScriptedModel([
    Respond(@test_support.tk_stop_response("hydrated answer")),
    Respond(
      @test_support.tk_tool_call_response(
        "session_read",
        "self_read",
        Json::object(Map::from_array([("session_id", Json::string("s-now"))])),
      ),
    ),
    Respond(
      @test_support.tk_tool_call_response(
        "session_read",
        "missing_read",
        Json::object(Map::from_array([("session_id", Json::string("ghost"))])),
      ),
    ),
    Respond(
      @test_support.tk_tool_call_response(
        "session_read",
        "hydrated_read",
        Json::object(
          Map::from_array([("session_id", Json::string("s-hydrated"))]),
        ),
      ),
    ),
    Respond(@test_support.tk_stop_response("all checked")),
  ])
  let agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(model)),
      @test_support.tk_ext(id="io", sessions=[store]),
    ],
    config=@posoco.agent_config(max_tool_rounds=Some(6)),
  )
  ignore(
    agent.run_turn(@test_support.tk_user_msg("hydrated question"), "s-hydrated"),
  )
  let res = agent.run_turn(@test_support.tk_user_msg("check"), "s-now")
  assert_eq(res.tool_results.length(), 3)
  match res.tool_results[0] {
    ToolReportedError(content~, ..) =>
      assert_true(content.contains("cannot read the active session"))
    _ => fail("expected self-read rejection")
  }
  match res.tool_results[1] {
    ToolReportedError(content~, ..) =>
      assert_true(content.contains("not found or empty"))
    _ => fail("expected missing session error")
  }
  match res.tool_results[2] {
    Success(content~, ..) => {
      assert_true(content.contains("hydrated question"))
      assert_true(content.contains("hydrated answer"))
    }
    _ => fail("expected hydrated session read to succeed")
  }

  // Governance: PipelineHook::tool_exposure can disable session_search/session_read (e.g. for subagents).
  let gated_model = @test_support.ScriptedModel([
    Respond(@test_support.tk_stop_response("subagent ok")),
  ])
  let gated_agent = @posoco.Agent(
    events=@posoco.EventSystem(),
    exts=[
      @test_support.tk_ext(id="model", model=Some(gated_model)),
      @test_support.tk_ext(id="io", sessions=[store], hooks=[
        DisableRecallHook::{ },
      ]),
    ],
    config=@posoco.agent_config(max_tool_rounds=Some(4)),
  )
  ignore(gated_agent.run_turn(@test_support.tk_user_msg("work"), "sub-1"))
  assert_eq(gated_model.received_tools[0].length(), 0)

  // Collision: extension declaring session_search alongside searchable SessionPort fails fast.
  let dup_tools = @test_support.RecordingToolProvider(
    [@test_support.tk_tool_def("session_search", "custom collision")],
    Map::from_array([]),
  )
  let collision : Result[@posoco.Agent, @error.CompositionError] = Ok(
    @posoco.Agent(
      events=@posoco.EventSystem(),
      exts=[
        @test_support.tk_ext(
          id="model",
          model=Some(@test_support.ScriptedModel([])),
        ),
        @test_support.tk_ext(id="io", sessions=[store], tools=[dup_tools]),
      ],
      config=@posoco.agent_config(max_tool_rounds=Some(4)),
    ),
  ) catch {
    e => Err(e)
  }
  match collision {
    Err(ToolCollision(name, _, ..)) => assert_eq(name, "session_search")
    _ => fail("expected ToolCollision on duplicate session_search")
  }
}
