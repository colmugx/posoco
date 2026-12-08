///|
/// One authoritative quota reading as stated by a provider. Nothing here is
/// estimated locally: `used_percent` exists only when the provider stated an
/// official percentage, and `reset_at_ms` only when the provider stated a
/// reset time (balance-style providers have neither).
///
/// `window` is a provider-owned opaque label string (examples: "5h", "weekly",
/// "balance"); posoco defines no fixed label vocabulary.
///
/// `amount` carries `(value, currency)` for balance-style readings whose
/// semantics are remaining funds rather than fraction of a window used.
/// `available` is the provider's own yes/no on whether the account can
/// currently serve requests, when it states one.
#derive(Eq, Debug)
pub(all) struct QuotaReading {
  window : String
  used_percent : Double?
  amount : (String, String)?
  available : Bool?
  reset_at_ms : Int64?
  fetched_at_ms : Int64
}

///|
pub extend QuotaReading with Eq::{not_equal, equal}

///|
pub extend QuotaReading with Debug::{to_repr}

///|
/// Optional provider-owned capability for reporting authoritative account
/// quota readings.
///
/// Deliberately segregated from `ModelPort` (Interface Segregation Principle)
/// so test doubles, local models, and quota-less gateways are never forced to
/// implement HTTP quota polling, while providers that expose official quota
/// endpoints own their own reporting instead of centralizing provider-specific
/// quota logic inside a router.
pub(open) trait QuotaPort {
  async fn read_quota(Self) -> Result[Array[QuotaReading], String]
}
