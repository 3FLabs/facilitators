// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.22;

/// @dev `FacilityAbsoluteCaps.getCap(uint16)` (grunt v1.4.0) is a public getter on the implementation
///      but is not declared on `IFacilityCaps`, and the grunt version pinned in this repo predates
///      both, so the guard declares the single view it needs here.
interface IFacilityAbsoluteCaps {
  /// @notice Returns the cap values of a pool.
  /// @param id The pool ID.
  /// @return cap     The remaining capacity: `hardCap - consumed`, floored at zero.
  /// @return hardCap The upper bound for the cap.
  function getCap(uint16 id) external view returns (uint128 cap, uint128 hardCap);
}

/// @title FacilityCapsStateGuard
/// @author 3F Protocol
/// @notice Stateless, read-only guard that asserts the hard caps of the shared deposit-cap pools
///         of a `FacilityAbsoluteCaps` match caller expectations, reverting otherwise.
/// @dev MUST be used as the FIRST call of a batch transaction (e.g. an EIP-7702 batch) executed
///      in the mode where any failing call reverts the whole batch, ahead of the
///      `FacilityAbsoluteCaps.adjustCap` calls that re-size the pools:
///
///        1. `guard.requirePools(caps, [(id, expectedHardCap), ...])`
///        2. `caps.adjustCap(id, targetHardCap - expectedHardCap)`, once per pool
///
///      A pool is stored as `(consumed, hardCap)`. Deposits and withdrawals move only `consumed`,
///      and `adjustCap` moves only `hardCap`. The guard checks only `hardCap`, which gives the
///      batch two properties:
///
///      - A deposit or withdrawal landing between the read the batch was built from and the
///        batch's inclusion does not revert it. It changes `consumed`, which the guard does not
///        read and `adjustCap` keeps, so the charge stays on the re-sized pool.
///      - The batch applies once. `adjustCap` is relative, so a resent batch would otherwise move
///        the hard cap a second time. The first inclusion moves `hardCap` away from
///        `expectedHardCap`, so a duplicate reverts here. A duplicate can only pass if the hard
///        cap is back at `expectedHardCap`, and it then lands on the same target.
///
///      Because the batch only proceeds when `hardCap == expectedHardCap`, each `adjustCap` lands
///      exactly on `targetHardCap`, and a shrink never reaches `adjustCap`'s zero floor.
///
///      `setCap` is not used to re-size a live pool, with or without this guard: it overwrites
///      `consumed` with `hardCap - cap`, which erases the charge of a deposit landing in between.
///      The guard does not read the consumption, so it cannot make `setCap` safe.
///
///      The guard holds no state and grants no permissions, so it is safe to call by anyone with
///      any arguments.
contract FacilityCapsStateGuard {
  /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
  /*                           STRUCTS                          */
  /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

  /// @notice Expected state for a single pool, as read from `getCap` when the batch was built.
  /// @param id              The pool ID.
  /// @param expectedHardCap The exact hard cap the pool must have.
  struct PoolCheck {
    uint16 id;
    uint128 expectedHardCap;
  }

  /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
  /*                           ERRORS                           */
  /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

  /// @notice Thrown when a pool's hard cap differs from the expected value.
  /// @param id              The pool ID.
  /// @param expectedHardCap The hard cap expected by the caller.
  /// @param actualHardCap   The pool's current hard cap.
  error StaleHardCap(uint16 id, uint128 expectedHardCap, uint128 actualHardCap);

  /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
  /*                           CHECKS                           */
  /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

  /// @notice Reverts unless every pool in `checks` has exactly the expected hard cap.
  /// @dev Call this first in a revert-on-failure batch so a revert here aborts the whole batch
  ///      before any pool is re-sized. Read-only: performs no writes and succeeds silently when
  ///      all checks pass. An empty `checks` array is a no-op. A pool that was never set has a
  ///      hard cap of zero, so expecting zero asserts it still has no capacity.
  /// @param caps   The FacilityAbsoluteCaps to read pool state from.
  /// @param checks The per-pool expectations to enforce.
  function requirePools(IFacilityAbsoluteCaps caps, PoolCheck[] calldata checks) external view {
    uint256 length = checks.length;
    for (uint256 i; i < length; i++) {
      PoolCheck calldata c = checks[i];
      // The remaining cap is ignored on purpose: it moves with every deposit and withdrawal.
      (, uint128 hardCap) = caps.getCap(c.id);
      if (hardCap != c.expectedHardCap) revert StaleHardCap(c.id, c.expectedHardCap, hardCap);
    }
  }
}
