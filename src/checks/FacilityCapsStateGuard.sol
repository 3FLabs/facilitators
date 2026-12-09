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
/// @notice Stateless, read-only guard that asserts the shared deposit-cap pools of a
///         `FacilityAbsoluteCaps` match caller expectations, reverting otherwise.
/// @dev MUST be used as the FIRST call of a batch transaction (e.g. an EIP-7702 batch) executed
///      in the mode where any failing call reverts the whole batch, ahead of the
///      `FacilityAbsoluteCaps.setCap` calls that re-size the pools. `setCap` overwrites a pool's
///      consumption with `hardCap - cap`, so a deposit landing between the read the batch was
///      built from and the batch's inclusion would have its charge erased. The guard re-reads
///      every pool first; if one no longer matches the expectations encoded when the batch was
///      signed, the guard reverts and every `setCap` reverts with it. The guard holds no state
///      and grants no permissions, so it is safe to call by anyone with any arguments.
///
///      Both the cap and the hard cap are checked for exact equality: any change to a pool since
///      the read (a consumption, a release, a `setCap` or an `adjustCap`) moves at least one of
///      them, except in the case below.
///
///      Known limitation: `getCap` floors the cap at zero, so it reads `cap = 0` whenever a pool's
///      consumption is at or above its hard cap (e.g. after `adjustCap` shrank the pool past its
///      remaining room). A release that leaves the consumption at or above the hard cap therefore
///      does not move `(cap, hardCap)` and goes undetected. This errs on the safe side: such a
///      pool has no room, so no deposit can charge it in between, and `setCap` can only erase a
///      release, leaving the pool with less room than intended, never more.
contract FacilityCapsStateGuard {
  /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
  /*                           STRUCTS                          */
  /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

  /// @notice Expected state for a single pool, as read from `getCap` when the batch was built.
  /// @param id              The pool ID.
  /// @param expectedCap     The exact remaining capacity the pool must have.
  /// @param expectedHardCap The exact hard cap the pool must have.
  struct PoolCheck {
    uint16 id;
    uint128 expectedCap;
    uint128 expectedHardCap;
  }

  /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
  /*                           ERRORS                           */
  /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

  /// @notice Thrown when a pool's cap or hard cap differs from the expected value.
  /// @param id              The pool ID.
  /// @param expectedCap     The remaining capacity expected by the caller.
  /// @param expectedHardCap The hard cap expected by the caller.
  /// @param actualCap       The pool's current remaining capacity.
  /// @param actualHardCap   The pool's current hard cap.
  error StalePool(uint16 id, uint128 expectedCap, uint128 expectedHardCap, uint128 actualCap, uint128 actualHardCap);

  /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
  /*                           CHECKS                           */
  /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

  /// @notice Reverts unless every pool in `checks` has exactly the expected cap and hard cap.
  /// @dev Call this first in a revert-on-failure batch so a revert here aborts the whole batch
  ///      before any pool is overwritten. Read-only: performs no writes and succeeds silently
  ///      when all checks pass. An empty `checks` array is a no-op. A pool that was never set
  ///      reads `(0, 0)`, so expecting `(0, 0)` asserts it is still unset.
  /// @param caps   The FacilityAbsoluteCaps to read pool state from.
  /// @param checks The per-pool expectations to enforce.
  function requirePools(IFacilityAbsoluteCaps caps, PoolCheck[] calldata checks) external view {
    uint256 length = checks.length;
    for (uint256 i; i < length; i++) {
      PoolCheck calldata c = checks[i];
      (uint128 cap, uint128 hardCap) = caps.getCap(c.id);
      if (cap != c.expectedCap || hardCap != c.expectedHardCap) {
        revert StalePool(c.id, c.expectedCap, c.expectedHardCap, cap, hardCap);
      }
    }
  }
}
