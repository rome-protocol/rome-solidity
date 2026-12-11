// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @notice The one bridge call the issuer contracts make.
interface IBridge {
    function bridgeMessage(
        uint32 destinationNetwork,
        address destinationAddress,
        bool forceUpdateGlobalExitRoot,
        bytes calldata metadata
    ) external payable;
}
