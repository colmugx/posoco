///|
test "ModelError::Transient formats status, retry_after_ms, stage, and bounded message" {
  let info = TransientErrorInfo(
    message="upstream bad gateway\nretry shortly",
    status_code=Some(502),
    retry_after_ms=Some(2000L),
    stage="http",
  )
  let err : ModelError = ModelError::Transient(info)
  inspect(
    err.to_string(),
    content="ModelError::Transient(status=502, retry_after_ms=2000, stage=http, message=upstream bad gateway retry shortly)",
  )
}

///|
test "TransientErrorInfo defaults optional fields cleanly" {
  let info = TransientErrorInfo(message="connection reset by peer")
  inspect(info.status_code == None, content="true")
  inspect(info.retry_after_ms == None, content="true")
  inspect(info.stage, content="transport")
  let err : ModelError = ModelError::Transient(info)
  inspect(
    err.to_string(),
    content="ModelError::Transient(status=none, retry_after_ms=none, stage=transport, message=connection reset by peer)",
  )
}
