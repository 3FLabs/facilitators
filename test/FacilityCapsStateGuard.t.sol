// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.22;

import {Test} from "forge-std/Test.sol";

import {FixedPointMathLib} from "solady/utils/FixedPointMathLib.sol";
import {SafeCastLib} from "solady/utils/SafeCastLib.sol";

import {FacilityCapsStateGuard, IFacilityAbsoluteCaps} from "src/checks/FacilityCapsStateGuard.sol";

/*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
/*                            MOCKS                           */
/*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

/// @notice Minimal FacilityAbsoluteCaps mock, since the pinned grunt version predates the real
///         contract (grunt v1.4.0). A pool is `(consumed, hardCap)` with the same `getCap` and
///         `adjustCap` maths; `consume`/`release` stand in for facility deposits and withdrawals.
///         Roles, cap-ID packing and room checks are left out.
contract MockFacilityAbsoluteCaps {
  struct Pool {
    uint128 consumed;
    uint128 hardCap;
  }

  mapping(uint16 => Pool) internal _pools;

  /*========== test helpers ==========*/

  /// @dev Writes raw pool state, including a consumption above the hard cap (which the real
  ///      contract reaches when `adjustCap` shrinks a pool past its remaining room).
  function setPool(uint16 id, uint128 consumed_, uint128 hardCap) external {
    _pools[id] = Pool(consumed_, hardCap);
  }

  /// @dev The raw consumption, which `getCap` only exposes floored against the hard cap.
  function consumed(uint16 id) external view returns (uint128) {
    return _pools[id].consumed;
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
    return (_cap(pool.consumed, pool.hardCap), pool.hardCap);
  }

  /// @dev Moves the hard cap by `delta` (stopping at zero) and keeps the consumption, like the
  ///      real `adjustCap`.
  function adjustCap(uint16 id, int256 delta) external returns (uint128 cap, uint128 hardCap) {
    Pool memory pool = _pools[id];
    if (delta < 0) {
      // The cast cannot truncate: the result is at most pool.hardCap.
      hardCap = uint128(FixedPointMathLib.zeroFloorSub(pool.hardCap, FixedPointMathLib.abs(delta)));
    } else {
      hardCap = SafeCastLib.toUint128(pool.hardCap + uint256(delta));
    }
    cap = _cap(pool.consumed, hardCap);
    _pools[id].hardCap = hardCap;
  }

  /// @dev Remaining capacity: hardCap - consumed, floored at zero.
  function _cap(uint128 consumed_, uint128 hardCap) internal pure returns (uint128) {
    // The cast cannot truncate: the result is at most hardCap.
    return uint128(FixedPointMathLib.zeroFloorSub(hardCap, consumed_));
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
  uint16 internal constant OTHER_POOL_ID = 4;
  uint16 internal constant UNSET_POOL_ID = 9;

  // State of both pools when the planner reads them.
  uint128 internal constant HARD_CAP = 1_000_000e18;
  uint128 internal constant CONSUMED = 400_000e18;

  // Hard caps the planner re-sizes a pool to in the batch tests.
  uint128 internal constant GROWN_HARD_CAP = 2_000_000e18;
  uint128 internal constant SHRUNK_HARD_CAP = 700_000e18;

  // A deposit or withdrawal landing between the planner's read and the batch.
  uint128 internal constant DEPOSIT = 25_000e18;

  /// @dev A pool the planner re-sizes: the hard cap it read and the hard cap it wants.
  struct Resize {
    uint16 id;
    uint128 expectedHardCap;
    uint128 targetHardCap;
  }

  function setUp() public {
    caps = new MockFacilityAbsoluteCaps();
    guard = new FacilityCapsStateGuard();
    batch = new MockBatchExecutor();

    caps.setPool(POOL_ID, CONSUMED, HARD_CAP);
    caps.setPool(OTHER_POOL_ID, CONSUMED, HARD_CAP);
  }

  /*========== helpers ==========*/

  function _check(uint16 id, uint128 expectedHardCap) internal pure returns (FacilityCapsStateGuard.PoolCheck memory) {
    return FacilityCapsStateGuard.PoolCheck({id: id, expectedHardCap: expectedHardCap});
  }

  function _singleCheck(uint16 id, uint128 expectedHardCap)
    internal
    pure
    returns (FacilityCapsStateGuard.PoolCheck[] memory checks)
  {
    checks = new FacilityCapsStateGuard.PoolCheck[](1);
    checks[0] = _check(id, expectedHardCap);
  }

  function _requirePools(FacilityCapsStateGuard.PoolCheck[] memory checks) internal view {
    guard.requirePools(IFacilityAbsoluteCaps(address(caps)), checks);
  }

  function _staleHardCap(uint16 id, uint128 expectedHardCap, uint128 actualHardCap)
    internal
    pure
    returns (bytes memory)
  {
    return abi.encodeWithSelector(FacilityCapsStateGuard.StaleHardCap.selector, id, expectedHardCap, actualHardCap);
  }

  function _hardCapDelta(uint128 expectedHardCap, uint128 targetHardCap) internal pure returns (int256) {
    return int256(uint256(targetHardCap)) - int256(uint256(expectedHardCap));
  }

  /// @dev The planner's re-size batch: the guard first, then one `adjustCap` per pool by the
  ///      difference between its target and the hard cap the planner read.
  function _resizeBatch(Resize[] memory resizes) internal view returns (MockBatchExecutor.Call[] memory calls) {
    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](resizes.length);
    calls = new MockBatchExecutor.Call[](1 + resizes.length);

    for (uint256 i; i < resizes.length; i++) {
      Resize memory resize = resizes[i];
      checks[i] = _check(resize.id, resize.expectedHardCap);
      calls[1 + i] = MockBatchExecutor.Call({
        target: address(caps),
        data: abi.encodeCall(
          MockFacilityAbsoluteCaps.adjustCap, (resize.id, _hardCapDelta(resize.expectedHardCap, resize.targetHardCap))
        )
      });
    }

    calls[0] = MockBatchExecutor.Call({
      target: address(guard),
      data: abi.encodeCall(FacilityCapsStateGuard.requirePools, (IFacilityAbsoluteCaps(address(caps)), checks))
    });
  }

  function _resizeBatch(uint16 id, uint128 expectedHardCap, uint128 targetHardCap)
    internal
    view
    returns (MockBatchExecutor.Call[] memory)
  {
    Resize[] memory resizes = new Resize[](1);
    resizes[0] = Resize({id: id, expectedHardCap: expectedHardCap, targetHardCap: targetHardCap});
    return _resizeBatch(resizes);
  }

  function _assertPool(uint16 id, uint128 expectedConsumed, uint128 expectedHardCap) internal view {
    (, uint128 hardCap) = caps.getCap(id);
    assertEq(hardCap, expectedHardCap, "hardCap");
    assertEq(caps.consumed(id), expectedConsumed, "consumed");
  }

  /*========== passing checks ==========*/

  function test_requirePools_passesOnMatchingHardCap() public view {
    _requirePools(_singleCheck(POOL_ID, HARD_CAP));
  }

  function test_requirePools_passesOnEmptyChecks() public view {
    _requirePools(new FacilityCapsStateGuard.PoolCheck[](0));
  }

  function test_requirePools_passesOnMultiplePools() public {
    caps.setPool(OTHER_POOL_ID, CONSUMED / 2, HARD_CAP / 2);

    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](2);
    checks[0] = _check(POOL_ID, HARD_CAP);
    checks[1] = _check(OTHER_POOL_ID, HARD_CAP / 2);
    _requirePools(checks);
  }

  function test_requirePools_passesOnUnsetPool() public view {
    // A pool that was never set has a hard cap of zero.
    _requirePools(_singleCheck(UNSET_POOL_ID, 0));
  }

  function test_requirePools_passesAfterConsume() public {
    // A deposit landed after the read: it moved the consumption, not the hard cap.
    caps.consume(POOL_ID, DEPOSIT);

    _requirePools(_singleCheck(POOL_ID, HARD_CAP));
  }

  function test_requirePools_passesAfterRelease() public {
    // A withdrawal landed after the read: it moved the consumption, not the hard cap.
    caps.release(POOL_ID, DEPOSIT);

    _requirePools(_singleCheck(POOL_ID, HARD_CAP));
  }

  /*========== reverting checks ==========*/

  function test_requirePools_revertsOnGrownHardCap() public {
    // Another manager grew the pool after the read.
    caps.adjustCap(POOL_ID, _hardCapDelta(HARD_CAP, GROWN_HARD_CAP));

    vm.expectRevert(_staleHardCap(POOL_ID, HARD_CAP, GROWN_HARD_CAP));
    _requirePools(_singleCheck(POOL_ID, HARD_CAP));
  }

  function test_requirePools_revertsOnShrunkHardCap() public {
    // Another manager shrank the pool after the read.
    caps.adjustCap(POOL_ID, _hardCapDelta(HARD_CAP, SHRUNK_HARD_CAP));

    vm.expectRevert(_staleHardCap(POOL_ID, HARD_CAP, SHRUNK_HARD_CAP));
    _requirePools(_singleCheck(POOL_ID, HARD_CAP));
  }

  function test_requirePools_revertsWhenUnsetPoolWasSet() public {
    caps.setPool(UNSET_POOL_ID, 0, HARD_CAP);

    vm.expectRevert(_staleHardCap(UNSET_POOL_ID, 0, HARD_CAP));
    _requirePools(_singleCheck(UNSET_POOL_ID, 0));
  }

  function test_requirePools_revertsWhenAnyCheckFails() public {
    // The first two pools match; the third pool's stale hard cap must still revert the whole call.
    caps.setPool(5, CONSUMED, GROWN_HARD_CAP);

    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](3);
    checks[0] = _check(POOL_ID, HARD_CAP);
    checks[1] = _check(OTHER_POOL_ID, HARD_CAP);
    checks[2] = _check(5, HARD_CAP);

    vm.expectRevert(_staleHardCap(5, HARD_CAP, GROWN_HARD_CAP));
    _requirePools(checks);
  }

  function test_requirePools_reportsFirstStalePool() public {
    caps.setPool(POOL_ID, CONSUMED, GROWN_HARD_CAP);
    caps.setPool(OTHER_POOL_ID, CONSUMED, SHRUNK_HARD_CAP);

    FacilityCapsStateGuard.PoolCheck[] memory checks = new FacilityCapsStateGuard.PoolCheck[](2);
    checks[0] = _check(POOL_ID, HARD_CAP);
    checks[1] = _check(OTHER_POOL_ID, HARD_CAP);

    vm.expectRevert(_staleHardCap(POOL_ID, HARD_CAP, GROWN_HARD_CAP));
    _requirePools(checks);
  }

  /*========== batch ==========*/

  function test_batch_growsHardCapToTarget() public {
    batch.execute(_resizeBatch(POOL_ID, HARD_CAP, GROWN_HARD_CAP));

    _assertPool(POOL_ID, CONSUMED, GROWN_HARD_CAP);
  }

  function test_batch_shrinksHardCapToTarget() public {
    batch.execute(_resizeBatch(POOL_ID, HARD_CAP, SHRUNK_HARD_CAP));

    _assertPool(POOL_ID, CONSUMED, SHRUNK_HARD_CAP);
  }

  function test_batch_resizesMultiplePools() public {
    Resize[] memory resizes = new Resize[](2);
    resizes[0] = Resize({id: POOL_ID, expectedHardCap: HARD_CAP, targetHardCap: GROWN_HARD_CAP});
    resizes[1] = Resize({id: OTHER_POOL_ID, expectedHardCap: HARD_CAP, targetHardCap: SHRUNK_HARD_CAP});

    batch.execute(_resizeBatch(resizes));

    _assertPool(POOL_ID, CONSUMED, GROWN_HARD_CAP);
    _assertPool(OTHER_POOL_ID, CONSUMED, SHRUNK_HARD_CAP);
  }

  function test_batch_keepsDepositLandingBeforeInclusion() public {
    // A deposit lands between the planner's read and the batch's inclusion.
    MockBatchExecutor.Call[] memory calls = _resizeBatch(POOL_ID, HARD_CAP, GROWN_HARD_CAP);
    caps.consume(POOL_ID, DEPOSIT);

    batch.execute(calls);

    // The batch did not revert, and the deposit's charge is still on the re-sized pool.
    _assertPool(POOL_ID, CONSUMED + DEPOSIT, GROWN_HARD_CAP);
  }

  function test_batch_keepsReleaseLandingBeforeInclusion() public {
    // A withdrawal lands between the planner's read and the batch's inclusion.
    MockBatchExecutor.Call[] memory calls = _resizeBatch(POOL_ID, HARD_CAP, GROWN_HARD_CAP);
    caps.release(POOL_ID, DEPOSIT);

    batch.execute(calls);

    // The batch did not revert, and the withdrawal's credit is still on the re-sized pool.
    _assertPool(POOL_ID, CONSUMED - DEPOSIT, GROWN_HARD_CAP);
  }

  function test_batch_resendRevertsAtTheCheck() public {
    MockBatchExecutor.Call[] memory calls = _resizeBatch(POOL_ID, HARD_CAP, GROWN_HARD_CAP);
    batch.execute(calls);

    // The first inclusion moved the hard cap, so the same batch no longer passes the guard.
    vm.expectRevert(_staleHardCap(POOL_ID, HARD_CAP, GROWN_HARD_CAP));
    batch.execute(calls);

    // `adjustCap` did not run a second time.
    _assertPool(POOL_ID, CONSUMED, GROWN_HARD_CAP);
  }

  function test_batch_staleHardCapAbortsEveryAdjustCap() public {
    Resize[] memory resizes = new Resize[](2);
    resizes[0] = Resize({id: POOL_ID, expectedHardCap: HARD_CAP, targetHardCap: GROWN_HARD_CAP});
    resizes[1] = Resize({id: OTHER_POOL_ID, expectedHardCap: HARD_CAP, targetHardCap: GROWN_HARD_CAP});
    MockBatchExecutor.Call[] memory calls = _resizeBatch(resizes);

    // Another manager re-sizes the second pool before the batch is included.
    caps.adjustCap(OTHER_POOL_ID, _hardCapDelta(HARD_CAP, SHRUNK_HARD_CAP));

    vm.expectRevert(_staleHardCap(OTHER_POOL_ID, HARD_CAP, SHRUNK_HARD_CAP));
    batch.execute(calls);

    // Neither pool was adjusted, including the one whose hard cap still matched.
    _assertPool(POOL_ID, CONSUMED, HARD_CAP);
    _assertPool(OTHER_POOL_ID, CONSUMED, SHRUNK_HARD_CAP);
  }

  /*========== fuzz ==========*/

  /// @dev No change of consumption since the read fails the check, including a consumption at
  ///      or above the hard cap, where `getCap` reads a remaining cap of zero.
  function testFuzz_requirePools_ignoresConsumption(uint128 hardCap, uint128 consumedAtRead, uint128 consumedNow)
    public
  {
    caps.setPool(POOL_ID, consumedAtRead, hardCap);
    FacilityCapsStateGuard.PoolCheck[] memory checks = _singleCheck(POOL_ID, hardCap);

    caps.setPool(POOL_ID, consumedNow, hardCap);
    _requirePools(checks);
  }

  /// @dev Any hard cap other than the expected one fails the check.
  function testFuzz_requirePools_revertsOnAnyOtherHardCap(uint128 expectedHardCap, uint128 actualHardCap) public {
    vm.assume(actualHardCap != expectedHardCap);
    caps.setPool(POOL_ID, CONSUMED, actualHardCap);

    vm.expectRevert(_staleHardCap(POOL_ID, expectedHardCap, actualHardCap));
    _requirePools(_singleCheck(POOL_ID, expectedHardCap));
  }

  /// @dev Behind the guard, the relative `adjustCap` lands exactly on the target hard cap, keeps
  ///      the consumption, and applies once.
  function testFuzz_batch_landsOnTargetOnce(uint128 expectedHardCap, uint128 targetHardCap, uint128 consumedAtRead)
    public
  {
    caps.setPool(POOL_ID, consumedAtRead, expectedHardCap);
    MockBatchExecutor.Call[] memory calls = _resizeBatch(POOL_ID, expectedHardCap, targetHardCap);

    batch.execute(calls);
    _assertPool(POOL_ID, consumedAtRead, targetHardCap);

    // A resend reverts at the check, unless the batch had no move to make and is a no-op.
    if (targetHardCap != expectedHardCap) {
      vm.expectRevert(_staleHardCap(POOL_ID, expectedHardCap, targetHardCap));
    }
    batch.execute(calls);
    _assertPool(POOL_ID, consumedAtRead, targetHardCap);
  }
}
