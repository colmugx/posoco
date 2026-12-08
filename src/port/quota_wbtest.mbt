///|
struct StaticQuotaPort {
  readings : Array[QuotaReading]
}

///|
impl QuotaPort for StaticQuotaPort with fn read_quota(self : StaticQuotaPort) -> Result[
  Array[QuotaReading],
  String,
] {
  Ok(self.readings)
}

///|
test "QuotaReading equality and QuotaPort trait object coercion" {
  let reading : QuotaReading = {
    window: "5h",
    used_percent: Some(42.5),
    amount: None,
    available: Some(true),
    reset_at_ms: Some(1_760_000_000_000L),
    fetched_at_ms: 1_759_990_000_000L,
  }
  let duplicate : QuotaReading = {
    window: "5h",
    used_percent: Some(42.5),
    amount: None,
    available: Some(true),
    reset_at_ms: Some(1_760_000_000_000L),
    fetched_at_ms: 1_759_990_000_000L,
  }
  inspect(reading == duplicate, content="true")
  let port : &QuotaPort = StaticQuotaPort::{ readings: [reading], }
  let _ = port
}
