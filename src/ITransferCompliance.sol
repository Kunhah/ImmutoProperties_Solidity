// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

interface ITransferCompliance {
    /**
     * @notice Optional compliance hook for ERC1155 transfers.
     * @dev Should mirror the ERC1155 transfer arguments to allow granular checks.
     */
    function canTransfer(
        address token,
        address from,
        address to,
        uint256[] calldata ids,
        uint256[] calldata amounts
    ) external view returns (bool, uint16);
}
