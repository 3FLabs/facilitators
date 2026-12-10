// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.22;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {FacilityCapsStateGuard} from "../src/checks/FacilityCapsStateGuard.sol";

/// @title DeployFacilityCapsStateGuard
/// @author 3F Protocol
/// @notice Deploys the stateless `FacilityCapsStateGuard` through the canonical CREATE2 factory
///         (`0x4e59b44847b379578588920cA78FbF26c0B4956C`, forge-std's `CREATE2_FACTORY`), so the
///         guard lands at the same address on every chain. The contract holds no state, takes no
///         constructor arguments, and needs no proxy or initialization.
/// @dev The address depends on the full init code, including its Solidity metadata hash, which can
///      vary between build contexts. Restore the metadata digest the salt was ground for before
///      calling the canonical factory, and verify the full init code hash so changes to executable
///      code cannot silently deploy a different contract.
contract DeployFacilityCapsStateGuard is Script {
  /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
  /*                         ADDRESSES                          */
  /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

  /// @notice CREATE2 salt, ground so the guard's address starts with `0x3fa77e57` ("3F ATTEST").
  /// @dev `cast create2 --deployer 0x4e59b44847b379578588920cA78FbF26c0B4956C --starts-with 3fa77e57
  ///      --init-code-hash EXPECTED_INIT_CODE_HASH` with the profile-default compiler settings.
  bytes32 internal constant SALT = 0xcb70e94ce399481e7a3c15a8aae0c6302a4fd262f70f2b9fa8afd71117df5618;

  /// @notice Deterministic deployment address of the guard on every chain.
  address internal constant EXPECTED_ADDRESS = 0x3Fa77e57656A780fF7d1335e5eCcb9d89EA94d54;

  /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
  /*                         INIT CODE                          */
  /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

  /// @dev The first `METADATA_DIGEST_OFFSET` bytes of the init code are executable code. The next
  ///      32 bytes are the IPFS digest in Solidity's CBOR metadata, which can vary between build
  ///      contexts; the remaining bytes are the fixed CBOR tail (compiler version and length).
  uint256 internal constant INIT_CODE_LENGTH = 583;
  uint256 internal constant METADATA_DIGEST_OFFSET = 540;

  /// @dev Metadata digest of the init code the salt was ground for.
  bytes32 internal constant METADATA_DIGEST = 0xced4d1ca1180cd63c69342f631febbedef6a2bd51228814e486144f4c37c5216;

  /// @dev Hash of the init code with `METADATA_DIGEST` restored.
  bytes32 internal constant EXPECTED_INIT_CODE_HASH =
    0xe2bc4405fdeab8b0db0f201f63851df05365a9d7b3663fbfb8733632a47d1de3;

  /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
  /*                           ERRORS                           */
  /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

  /// @notice Thrown when the expected address has no deployed code after the factory call.
  error GuardCodeMissing(address expected);

  /// @notice Thrown if the compiled init code differs from the code the salt was ground for.
  error UnexpectedGuardInitCode();

  /// @notice Thrown if the canonical CREATE2 factory rejects the deployment.
  error GuardDeploymentFailed();

  /*´:°•.°+.*•´.*:˚.°*.˚•´.°:°•.°•.*•´.*:˚.°*.˚•´.°:°•.°+.*•´.*:*/
  /*                            RUN                             */
  /*.•°:°.´+˚.*°.˚:*.´•*.+°.•°:´*.´•*.•°.•°:°.´:•˚°.*°.˚:*.´+°.•*/

  /// @notice Deploys the guard via CREATE2 and asserts the deterministic address.
  function run() external {
    bytes memory initCode = type(FacilityCapsStateGuard).creationCode;
    if (initCode.length != INIT_CODE_LENGTH) revert UnexpectedGuardInitCode();

    bytes32 metadataDigest = METADATA_DIGEST;
    assembly ("memory-safe") {
      mstore(add(add(initCode, 0x20), METADATA_DIGEST_OFFSET), metadataDigest)
    }
    if (keccak256(initCode) != EXPECTED_INIT_CODE_HASH) revert UnexpectedGuardInitCode();

    vm.startBroadcast();
    (bool success,) = CREATE2_FACTORY.call(abi.encodePacked(SALT, initCode));
    vm.stopBroadcast();
    if (!success) revert GuardDeploymentFailed();

    if (EXPECTED_ADDRESS.code.length == 0) revert GuardCodeMissing(EXPECTED_ADDRESS);

    console2.log("FacilityCapsStateGuard:", EXPECTED_ADDRESS);
  }
}
