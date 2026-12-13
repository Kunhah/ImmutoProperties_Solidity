// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 * @notice Minimal referral stub to keep ERC1155Trade compilable.
 * @dev Extend with real referral logic if needed.
 */
contract ReferralSystem {
    function distributeReferralRewards(
        address,
        /*payer*/
        address,
        /*paymentToken*/
        uint256 /*amount*/
    )
        internal
        pure
        returns (uint256)
    {
        return 0;
    }
}
