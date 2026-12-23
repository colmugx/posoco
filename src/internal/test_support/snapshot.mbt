///|

///|
fn snapshot_session(
  messages : Array[@kernel.Message],
  metadata : Map[String, Json],
) -> @types.Session {
  {
    messages: @message_snapshot.snapshot_messages(messages),
    metadata: @message_snapshot.snapshot_metadata(metadata),
  }
}

///|
/// Deep-copy a `@kernel.ToolDef`.
pub fn snapshot_tool_def(tool : @kernel.ToolDef) -> @kernel.ToolDef {
  ToolDef(
    name=tool.name,
    description=tool.description,
    input_schema=@message_snapshot.snapshot_json(tool.input_schema),
    owner=tool.owner,
    policy=tool.policy,
    provenance=tool.provenance,
    exposure=tool.exposure,
  )
}

///|
fn snapshot_completion(completion : @kernel.Completion) -> @kernel.Completion {
  let msg = completion.message
  Completion(
    content=msg.content.map(@message_snapshot.snapshot_content),
    tool_calls=msg.tool_calls.map(@message_snapshot.snapshot_tool_call),
    reasoning=msg.reasoning,
    finish_reason=msg.finish_reason,
    usage=completion.usage,
    malformed_tool_call_ids=completion.malformed_tool_call_ids,
  )
}

///|
fn snapshot_model_call_result(
  result : @kernel.ModelCallResult,
) -> @kernel.ModelCallResult {
  {
    completion: snapshot_completion(result.completion),
    processed_messages: @message_snapshot.snapshot_messages(
      result.processed_messages,
    ),
  }
}
