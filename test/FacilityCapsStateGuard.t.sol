// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.22;

import {Test} from "forge-std/Test.sol";

import {FacilityCapsStateGuard, IFacilityAbsoluteCaps} from "src/checks/FacilityCapsStateGuard.sol";

/*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
/*                            MOCKS                           */
/*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

/// @notice Minimal FacilityAbsoluteCaps mock, since the pinned grunt version predates the real
///         contract (grunt v1.4.0). A pool is `(consumed, hardCap)` with the same `getCap` and
///         `setCap` maths; `consume`/`release` stand in for facility deposits and withdrawals.
///         Roles, cap-ID packing and room checks are left out.
contract MockFacilityAbsoluteCaps {
  error CapAboveHardCap();

  struct Pool {
    uint128 consumed;
    uint128 hardCap;
  }

  mapping(uint16 => Pool) internal _pools;

  /*========== test setup helpers ==========*/

  /// @dev Writes raw pool state, including a consumption above the hard cap (which the real
  ///      contract reaches when `adjustCap` shrinks a pool past its remaining room).
  function setPool(uint16 id, uint128 consumed, uint128 hardCap) external {
    _pools[id] = Pool(consumed, hardCap);
  }

  function consume(uint16 id, uint128 amount) external {
    _pools[id].consumed += amount;
  }

  function release(uint16 id, uint128 amount) external {
    _pools[id].consumed -= amount;
  }

  /*========== FacilityAbsoluteCaps surface used by the guard and the batch ==========*/

  function getCap(uint16 id) external view returns (uint128 cap, uint128 hardCap) {
    Pool memory pool = _pools[id];
    cap = pool.consumed >= pool.hardCap ? 0 : pool.hardCap - pool.consumed;
    return (cap, pool.hardCap);
  }

  /// @dev Overwrites the consumption with `hardCap - cap`, like the real `setCap`.
  function setCap(uint16 id, uint128 cap, uint128 hardCap) external {
    if (cap > hardCap) revert CapAboveHardCap();
    _pools[id] = Pool(hardCap - cap, hardCap);
  }
}

/// @notice Stand-in for the facilitator EOA's EIP-7702 batch in revert-on-failure mode: runs the
///         calls in order and bubbles up the first revert, which undoes every earlier call.
contract MockBatchExecutor {
  struct Call {
    address target;
    bytes data;
  }

  function execute(Call[] calldata calls) external {
    for (uint256 i; i < calls.length; i++) {
      (bool success, bytes memory result) = calls[i].target.call(calls[i].data);
      if (!success) {
        assembly ("memory-safe") {
          revert(add(result, 0x20), mload(result))
        }
      }
    }
  }
}

/*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
/*                            TESTS                           */
/*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

contract FacilityCapsStateGuardTest is Test {
  FacilityCapsStateGuard internal guard;
  MockFacilityAbsoluteCaps internal caps;
  MockBatchExecutor internal batch;

  uint16 internal constant POOL_ID = 3;
  uint16 internal constant UNSET_POOL_ID = 9;
  uint128 internal constant HARD_CAP = 1_000_000e18;
  uint128 internal constant CAP = 600_000e18;
  uint128 internal constant DEPOSIT = 25_000e18;

  // Re-size target for the batch tests: doubles the hard cap, keeping the 400_000e18 consumption.
  uint128 internal constant NEW_HARD_CAP = 2_000_000e18;
  uint128 internal constant NEW_CAP = 1_600_000e18;

  function setUp() public {
    caps = new MockFacilityAbsoluteCaps();
    guard = new FacilityCapsStateGuard();
    batch = new MockBatchExecutor();

    caps.setCap(POOL_ID, CAP, HARD_CAP);
  }

  /*========== helpers ==========*/

  function _check(uint16 id, uint128 expectedCap, uint128 expectedHardCap)
    internal
    pure
    returns (FacilityCapsStateGuard.PoolCheck memory)
  {
    return FacilityCapsStateGuard.PoolCheck({id: id, expectedCap: expectedCap, expectedHardCap: expectedHardCap});
  }

  function _requirePools(FacilityCapsStateGuard.PoolCheck[] memory checks) internal view {
    guard.requirePools(IFacilityAbsoluteCaps(address(caps)), checks);
  }

  function _stalePool(uint16 id, uint128 expectedCap, uint128 expectedHardCap, uint128 actualCap, uint128 actualHardCap)
    internal
    pure
    returns (bytes memory)
  {
    return abi.encodeWithSelector(
      FacilityCapsStateGuard.StalePool.selector, id, expectedCap, expectedHardCap, actualCap, actualHardCap
    );
  }

  /// @dev The orchestrator's re-size batch, built from the pool state read in `setUp`: the guard
  ///      first, then `setCap`.
  function _resizeBatch() internal view returns (MockBatchExecutor.Call[] memory calls) {
    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](1);
    checks[0] = _check(POOL_ID, CAP, HARD_CAP);

    calls = new MockBatchExecutor.Call[](2);
    calls[0] = MockBatchExecutor.Call({
      target: address(guard),
      data: abi.encodeCall(FacilityCapsStateGuard.requirePools, (IFacilityAbsoluteCaps(address(caps)), checks))
    });
    calls[1] = MockBatchExecutor.Call({
      target: address(caps), data: abi.encodeCall(MockFacilityAbsoluteCaps.setCap, (POOL_ID, NEW_CAP, NEW_HARD_CAP))
    });
  }

  /*========== passing checks ==========*/

  function test_requirePools_passesOnMatchingState() public view {
    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](1);
    checks[0] = _check(POOL_ID, CAP, HARD_CAP);
    _requirePools(checks);
  }

  function test_requirePools_passesOnEmptyChecks() public view {
    _requirePools(new FacilityCapsStateGuard.PoolCheck[](0));
  }

  function test_requirePools_passesOnMultiplePools() public {
    caps.setCap(4, CAP / 2, HARD_CAP / 2);

    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](2);
    checks[0] = _check(POOL_ID, CAP, HARD_CAP);
    checks[1] = _check(4, CAP / 2, HARD_CAP / 2);
    _requirePools(checks);
  }

  function test_requirePools_passesOnUnsetPool() public view {
    // A pool that was never set reads (0, 0).
    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](1);
    checks[0] = _check(UNSET_POOL_ID, 0, 0);
    _requirePools(checks);
  }

  /*========== reverting checks ==========*/

  function test_requirePools_revertsOnStaleCap() public {
    // A deposit landed after the read: the cap dropped, the hard cap did not move.
    caps.consume(POOL_ID, DEPOSIT);

    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](1);
    checks[0] = _check(POOL_ID, CAP, HARD_CAP);

    vm.expectRevert(_stalePool(POOL_ID, CAP, HARD_CAP, CAP - DEPOSIT, HARD_CAP));
    _requirePools(checks);
  }

  function test_requirePools_revertsOnStaleHardCap() public {
    // Another manager re-sized the hard cap but kept the remaining cap.
    caps.setCap(POOL_ID, CAP, HARD_CAP * 2);

    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](1);
    checks[0] = _check(POOL_ID, CAP, HARD_CAP);

    vm.expectRevert(_stalePool(POOL_ID, CAP, HARD_CAP, CAP, HARD_CAP * 2));
    _requirePools(checks);
  }

  function test_requirePools_revertsWhenUnsetPoolWasSet() public {
    caps.setCap(UNSET_POOL_ID, CAP, HARD_CAP);

    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](1);
    checks[0] = _check(UNSET_POOL_ID, 0, 0);

    vm.expectRevert(_stalePool(UNSET_POOL_ID, 0, 0, CAP, HARD_CAP));
    _requirePools(checks);
  }

  function test_requirePools_revertsWhenAnyCheckFails() public {
    // The first two pools match; the third pool's stale cap must still revert the whole call.
    caps.setCap(4, CAP / 2, HARD_CAP / 2);
    caps.setCap(5, CAP / 4, HARD_CAP / 4);
    caps.consume(5, DEPOSIT);

    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](3);
    checks[0] = _check(POOL_ID, CAP, HARD_CAP);
    checks[1] = _check(4, CAP / 2, HARD_CAP / 2);
    checks[2] = _check(5, CAP / 4, HARD_CAP / 4);

    vm.expectRevert(_stalePool(5, CAP / 4, HARD_CAP / 4, CAP / 4 - DEPOSIT, HARD_CAP / 4));
    _requirePools(checks);
  }

  /*========== known limitation ==========*/

  function test_requirePools_missesReleaseWhileAtOrAboveHardCap() public {
    // Consumption above the hard cap reads cap = 0.
    caps.setPool(POOL_ID, HARD_CAP + 2 * DEPOSIT, HARD_CAP);

    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](1);
    checks[0] = _check(POOL_ID, 0, HARD_CAP);

    // A release that keeps the consumption at the hard cap still reads (0, HARD_CAP): not detected.
    caps.release(POOL_ID, 2 * DEPOSIT);
    _requirePools(checks);

    // A release that brings the consumption below the hard cap reopens room: detected.
    caps.release(POOL_ID, DEPOSIT);
    vm.expectRevert(_stalePool(POOL_ID, 0, HARD_CAP, DEPOSIT, HARD_CAP));
    _requirePools(checks);
  }

  /*========== batch ==========*/

  function test_batch_setsCapsOnMatchingState() public {
    batch.execute(_resizeBatch());

    (uint128 cap, uint128 hardCap) = caps.getCap(POOL_ID);
    assertEq(cap, NEW_CAP);
    assertEq(hardCap, NEW_HARD_CAP);
  }

  function test_batch_staleStateAbortsSetCap() public {
    // A deposit lands between the orchestrator's read and the batch's inclusion.
    MockBatchExecutor.Call[] memory calls = _resizeBatch();
    caps.consume(POOL_ID, DEPOSIT);

    vm.expectRevert(_stalePool(POOL_ID, CAP, HARD_CAP, CAP - DEPOSIT, HARD_CAP));
    batch.execute(calls);

    // `setCap` did not run, so the deposit's charge is still on the pool.
    (uint128 cap, uint128 hardCap) = caps.getCap(POOL_ID);
    assertEq(cap, CAP - DEPOSIT);
    assertEq(hardCap, HARD_CAP);
  }

  /*========== fuzz ==========*/

  /// @dev Any change of consumption since the read is detected, except a change between two
  ///      values at or above the hard cap (the documented limitation).
  function testFuzz_requirePools_detectsConsumptionChange(uint128 hardCap, uint128 consumedAtRead, uint128 consumedNow)
    public
  {
    caps.setPool(POOL_ID, consumedAtRead, hardCap);
    (uint128 capAtRead,) = caps.getCap(POOL_ID);

    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](1);
    checks[0] = _check(POOL_ID, capAtRead, hardCap);

    caps.setPool(POOL_ID, consumedNow, hardCap);
    bool bothAtOrAboveHardCap = consumedAtRead >= hardCap && consumedNow >= hardCap;
    if (consumedNow != consumedAtRead && !bothAtOrAboveHardCap) {
      (uint128 capNow,) = caps.getCap(POOL_ID);
      vm.expectRevert(_stalePool(POOL_ID, capAtRead, hardCap, capNow, hardCap));
    }
    _requirePools(checks);
  }
}
