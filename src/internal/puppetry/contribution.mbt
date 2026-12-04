///|

///|
/// Immutable context handed to each JournalContributor at pre-commit time.
/// Contributors read this to decide what (if anything) to propose.
#derive(Eq, Debug)
pub(all) struct PreCommitContext {
  run_id : RunId
  turn_id : TurnId
  session_id : SessionId
  savepoint_id : String
  savepoint_kind : SavepointKind
  /// Base entries the reducer/Puppet already produced for this savepoint.
  /// Read-only; contributors must NOT mutate this array.
  base_entries : Array[JournalEntry]
  /// Current committed revision (before this savepoint commits).
  current_revision : Int32
  /// Catalog version active for this run. Read-only.
  catalog_version : CatalogVersion
}

///|
/// Typed contribution from a JournalContributor. Carries:
/// - `contributor_id`: stable identifier of the proposing contributor
#derive(Eq, Debug)
pub(all) struct JournalContribution {
  contributor_id : String
  provenance : String
  proposed_entries : Array[JournalEntry]
}

///|
/// Typed error a contributor returns (or raises) when it cannot produce a
/// contribution. The coordinator surfaces this as `SavepointFailed` with
/// `ContributorRaised` cause.
pub(all) suberror ContributionError {
  /// Contributor encountered an internal error and cannot propose.
  Internal(contributor_id~ : String, detail~ : String)
  /// Contributor observed inconsistent state (e.g. wrong run id).
  Inconsistent(contributor_id~ : String, detail~ : String)
}

///|
pub impl Show for ContributionError with fn to_string(self : ContributionError) -> String {
  match self {
    Internal(contributor_id~, detail~) =>
      "Internal(\{contributor_id}: \{detail})"
    Inconsistent(contributor_id~, detail~) =>
      "Inconsistent(\{contributor_id}: \{detail})"
  }
}

///|
/// Port: pre-commit contributor. Receives an immutable PreCommitContext,
/// returns a JournalContribution of proposed entries or a typed error.
pub(open) trait JournalContributor {
  /// Stable identifier for this contributor. Used in diagnostics and in
  /// the contribution's `contributor_id` field.
  fn contributor_id(Self) -> String

  /// Human-readable provenance. Examples: "memory_store", "audit_log".
  fn provenance(Self) -> String

  /// Propose entries for the given pre-commit context. Returns a
  /// JournalContribution (possibly empty) or raises ContributionError.
  fn contribute(Self, PreCommitContext) -> JournalContribution raise ContributionError
}

///|

///|
/// Frozen pending batch. Built by `prepare_batch`; committed by `commit`.
/// Once frozen, neither contributors nor subscribers can mutate it.
#derive(Eq, Debug)
pub(all) struct FrozenBatch {
  savepoint_id : String
  savepoint_kind : SavepointKind
  expected_revision : Int32
  entries : Array[JournalEntry]
  /// Set of entry dedup keys, captured at freeze time. Used to detect
  /// post-freeze mutation of the underlying arrays.
  frozen_entry_keys : Array[String]
}

///|
fn prepare_batch(
  ctx : PreCommitContext,
  contributors : Array[&JournalContributor],
) -> FrozenBatch raise PuppetError {
  // Collect contributions.
  let all_entries : Array[JournalEntry] = []
  for base in ctx.base_entries {
    all_entries.push(base)
  }
  let seen_keys : Map[String, Bool] = Map::from_array([])
  // Validate base entries first.
  for entry in ctx.base_entries {
    let key = entry_dedup_key(entry.identity)
    if seen_keys.contains(key) {
      raise SavepointFailed(
        kind=ctx.savepoint_kind.to_string(),
        cause=ValidationFailed(detail="duplicate base entry id: \{key}"),
      )
    }
    seen_keys[key] = true
    validate_entry(entry, ctx)
  }
  // Call each contributor.
  for contributor in contributors {
    let contribution : JournalContribution = contributor.contribute(ctx) catch {
      e =>
        raise SavepointFailed(
          kind=ctx.savepoint_kind.to_string(),
          cause=ContributorRaised(
            contributor_id=contributor.contributor_id(),
            detail=e.to_string(),
          ),
        )
    }
    // Validate each proposed entry.
    for entry in contribution.proposed_entries {
      let key = entry_dedup_key(entry.identity)
      if seen_keys.contains(key) {
        raise SavepointFailed(
          kind=ctx.savepoint_kind.to_string(),
          cause=ValidationFailed(
            detail="duplicate proposed entry id from '\{contribution.contributor_id}': \{key}",
          ),
        )
      }
      seen_keys[key] = true
      validate_entry(entry, ctx)
      // Contributor provenance must match the registered contributor.
      if entry.identity.run_id != ctx.run_id {
        raise SavepointFailed(
          kind=ctx.savepoint_kind.to_string(),
          cause=ValidationFailed(
            detail="contribution '\{contribution.contributor_id}' targets wrong run id",
          ),
        )
      }
      all_entries.push(entry)
    }
  }
  // Freeze: snapshot entry keys.
  let frozen_keys : Array[String] = []
  for entry in all_entries {
    frozen_keys.push(entry_dedup_key(entry.identity))
  }
  {
    savepoint_id: ctx.savepoint_id,
    savepoint_kind: ctx.savepoint_kind,
    expected_revision: ctx.current_revision,
    entries: all_entries,
    frozen_entry_keys: frozen_keys,
  }
}

///|
fn validate_entry(
  entry : JournalEntry,
  ctx : PreCommitContext,
) -> Unit raise PuppetError {
  // Entry savepoint kind must match the context's savepoint kind.
  if !(entry.identity.kind == ctx.savepoint_kind) {
    raise SavepointFailed(
      kind=ctx.savepoint_kind.to_string(),
      cause=ValidationFailed(
        detail="entry kind '\{entry.identity.kind.to_string()}' does not match savepoint kind '\{ctx.savepoint_kind.to_string()}'",
      ),
    )
  }
  // Entry savepoint id must match.
  if entry.identity.savepoint_id != ctx.savepoint_id {
    raise SavepointFailed(
      kind=ctx.savepoint_kind.to_string(),
      cause=ValidationFailed(
        detail="entry savepoint id '\{entry.identity.savepoint_id}' does not match '\{ctx.savepoint_id}'",
      ),
    )
  }
  // Entry run id must match.
  if entry.identity.run_id != ctx.run_id {
    raise SavepointFailed(
      kind=ctx.savepoint_kind.to_string(),
      cause=ValidationFailed(detail="entry run id mismatch"),
    )
  }
  // Entry turn id must match (unless savepoint is RunTerminal which may
  // span the whole run).
  match ctx.savepoint_kind {
    RunTerminal => ()
    _ =>
      if entry.identity.turn_id != ctx.turn_id {
        raise SavepointFailed(
          kind=ctx.savepoint_kind.to_string(),
          cause=ValidationFailed(detail="entry turn id mismatch"),
        )
      }
  }
}

///|
fn commit_batch(
  journal : &RunJournal,
  batch : FrozenBatch,
) -> Int32 raise PuppetError {
  // Post-freeze integrity check: verify entry keys still match.
  let current_keys : Array[String] = []
  for entry in batch.entries {
    current_keys.push(entry_dedup_key(entry.identity))
  }
  if current_keys.length() != batch.frozen_entry_keys.length() {
    raise SavepointFailed(
      kind=batch.savepoint_kind.to_string(),
      cause=BarrierFailed(
        detail="post-freeze mutation detected: entry count changed",
      ),
    )
  }
  for i in 0..<current_keys.length() {
    if current_keys[i] != batch.frozen_entry_keys[i] {
      raise SavepointFailed(
        kind=batch.savepoint_kind.to_string(),
        cause=BarrierFailed(
          detail="post-freeze mutation detected: entry key changed",
        ),
      )
    }
  }
  // Delegate to journal.
  journal.append(batch.entries)
}
