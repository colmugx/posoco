///|
/// The phase gate. Holds the current macro-phase and (optionally) the
/// outstanding lease. All transitions go through `transition` / `acquire`
pub struct PhaseGate {
  phase : PuppetPhase
  lease : OperationLease?
  /// Run id currently bound to the gate (None when Idle). Survives
  /// Active→Suspended→Active.
  active_run_id : RunId?
  /// Turn id currently bound to the gate. Replaced on follow_up.
  active_turn_id : TurnId?
  /// Suspension id when in Suspended phase. None otherwise.
  active_suspension_id : String?
}

///|
fn PhaseGate::idle() -> PhaseGate {
  {
    phase: Idle,
    lease: None,
    active_run_id: None,
    active_turn_id: None,
    active_suspension_id: None,
  }
}

///|
fn PhaseGate::phase(self : PhaseGate) -> PuppetPhase {
  self.phase
}

///|
fn PhaseGate::lease(self : PhaseGate) -> OperationLease? {
  self.lease
}

///|
/// Decide whether an operation class is allowed in the current phase.
/// Returns `Ok` if allowed, or a typed `PuppetError` describing the
fn PhaseGate::authorise(
  self : PhaseGate,
  operation : OperationClass,
) -> Unit raise PuppetError {
  match (self.phase, operation) {
    (Idle, Prompt) => ()
    (Idle, Structural) => ()
    (Idle, InFlight) =>
      raise OperationNotAllowedInPhase(
        phase=Idle,
        operation~,
        detail="no active run; InFlight operations require Active or Suspended",
      )

    // Active accepts InFlight (steer/follow_up/abort). It rejects Prompt
    // (one Run at a time) and Structural (compaction during a Run corrupts).
    (Active, InFlight) => ()
    (Active, Prompt) =>
      raise OperationNotAllowedInPhase(
        phase=Active,
        operation~,
        detail="a run is already active; second prompt rejected",
      )
    (Active, Structural) =>
      raise OperationNotAllowedInPhase(
        phase=Active,
        operation~,
        detail="structural operations require Idle phase",
      )
    (Suspended, InFlight) => ()
    (Suspended, Prompt) =>
      raise OperationNotAllowedInPhase(
        phase=Suspended,
        operation~,
        detail="a run is suspended; resume or abort it first",
      )
    (Suspended, Structural) =>
      raise OperationNotAllowedInPhase(
        phase=Suspended,
        operation~,
        detail="structural operations require Idle phase",
      )
    // Terminalizing / ShuttingDown / Shutdown reject everything.
    (Terminalizing, _) =>
      raise OperationNotAllowedInPhase(
        phase=Terminalizing,
        operation~,
        detail="terminalization in progress",
      )
    (ShuttingDown, _) =>
      raise OperationNotAllowedInPhase(
        phase=ShuttingDown,
        operation~,
        detail="shutdown in progress",
      )
    (Shutdown, _) => raise AfterShutdown(command=operation.to_string())
  }
}

///|
/// Acquire a structural lease for a new prompt/continue. Returns the updated
/// gate and the lease on success. Raises typed errors for:
fn PhaseGate::acquire_prompt(
  self : PhaseGate,
  operation_id : String,
  run_id : RunId,
  turn_id : TurnId,
) -> (PhaseGate, OperationLease) raise PuppetError {
  self.authorise(Prompt)
  match self.lease {
    Some(existing) =>
      raise LeaseHeld(operation_id~, held_by=existing.operation_id)
    None => ()
  }
  let lease : OperationLease = {
    operation_id,
    acquired_phase: self.phase,
    run_id,
    turn_id,
  }
  let next : PhaseGate = {
    phase: self.phase,
    lease: Some(lease),
    active_run_id: Some(run_id),
    active_turn_id: Some(turn_id),
    active_suspension_id: None,
  }
  (next, lease)
}

///|
/// Apply a transition. The caller
/// it has already acquired/released the lease as appropriate. Raises typed
fn PhaseGate::transition(
  self : PhaseGate,
  to : PuppetPhase,
) -> PhaseGate raise PuppetError {
  let legal = check_transition(self.phase, to)
  if !legal {
    raise IllegalPhaseTransition(
      from=self.phase,
      to~,
      operation=Prompt, // operation context is supplied by callers via separate methods
      detail="no legal edge between these phases",
    )
  }
  match to {
    Idle =>
      {
        phase: Idle,
        lease: None,
        active_run_id: None,
        active_turn_id: None,
        active_suspension_id: None,
      }
    Active =>
      {
        phase: Active,
        lease: self.lease,
        active_run_id: self.active_run_id,
        active_turn_id: self.active_turn_id,
        active_suspension_id: None,
      }
    Suspended =>
      // Active→Suspended: everything preserved; suspension_id set by
      // `transition_to_suspended`.
      {
        phase: Suspended,
        lease: self.lease,
        active_run_id: self.active_run_id,
        active_turn_id: self.active_turn_id,
        active_suspension_id: self.active_suspension_id,
      }
    Terminalizing =>
      // Active/Suspended→Terminalizing: keep run id for diagnostics; lease
      // is released by the puppet on the final terminal dispatch.
      {
        phase: Terminalizing,
        lease: self.lease,
        active_run_id: self.active_run_id,
        active_turn_id: self.active_turn_id,
        active_suspension_id: None,
      }
    ShuttingDown =>
      {
        phase: ShuttingDown,
        lease: None,
        active_run_id: None,
        active_turn_id: None,
        active_suspension_id: None,
      }
    Shutdown =>
      {
        phase: Shutdown,
        lease: None,
        active_run_id: None,
        active_turn_id: None,
        active_suspension_id: None,
      }
  }
}

///|
fn check_transition(from : PuppetPhase, to : PuppetPhase) -> Bool {
  match (from, to) {
    // From Idle: only to Active (prompt) or ShuttingDown.
    (Idle, Active) => true
    (Idle, ShuttingDown) => true
    (Idle, _) => false
    // From Active: to Suspended, Terminalizing, or ShuttingDown.
    (Active, Suspended) => true
    (Active, Terminalizing) => true
    (Active, ShuttingDown) => true
    (Active, _) => false
    // From Suspended: to Active (resume), Terminalizing (abort), ShuttingDown.
    (Suspended, Active) => true
    (Suspended, Terminalizing) => true
    (Suspended, ShuttingDown) => true
    (Suspended, _) => false
    // From Terminalizing: only to Idle.
    (Terminalizing, Idle) => true
    (Terminalizing, _) => false
    // From ShuttingDown: only to Shutdown.
    (ShuttingDown, Shutdown) => true
    (ShuttingDown, _) => false
    // From Shutdown: nowhere.
    (Shutdown, _) => false
  }
}

///|
/// Enter Suspended phase with a suspension id. Called by the Puppet when
/// the reducer transitions to Suspended. Keeps run/turn identity.
fn PhaseGate::enter_suspended(
  self : PhaseGate,
  suspension_id : String,
) -> PhaseGate raise PuppetError {
  let next = self.transition(Suspended)
  {
    phase: next.phase,
    lease: next.lease,
    active_run_id: next.active_run_id,
    active_turn_id: next.active_turn_id,
    active_suspension_id: Some(suspension_id),
  }
}
