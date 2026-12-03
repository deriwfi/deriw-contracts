// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @title IPoolBridgeRouter
/// @notice The subset of `UserL3ToL2Router` that DerSwapPool needs
/// @dev The gateway only accepts calls from the router, so a pool bridges through it instead of
///      calling `outboundTransfer` directly
interface IPoolBridgeRouter {
    /// @notice Bridge tokens on behalf of the caller
    /// @param _token Token held by the caller, pulled in before the bridge
    /// @param _l2Token Its representation on the destination chain
    /// @param _to Recipient on the destination chain
    /// @param _amount Amount to bridge
    function outboundTransferForPool(
        address _token,
        address _l2Token,
        address _to,
        uint256 _amount
    ) external payable returns (bytes memory);
}
