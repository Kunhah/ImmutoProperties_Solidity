// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/**
 * @notice Shared structs and errors for real estate style orderbooks.
 * @dev Kept minimal so multiple contracts can reuse the same types.
 */
library RealStateLib {
    /* ============================= ERRORS ============================= */

    error PropertyDoesNotExist();
    error InvalidStartEndIndex(uint256 start, uint256 end, uint256 length);
    error InvalidOrderId();
    error InvalidOrderType();
    error NotTheOrderIssuer(address expected, address actual);
    error OrderIsNotActive(uint256 orderId);
    error OrderIsAlreadyActive(uint256 orderId);
    error InvalidArrayLength();
    error NotEnoughRemaining(uint256 remaining, uint256 requested);
    error ZeroAmount();
    error CannotTradeWithSelf();

    /* ============================= ENUMS ============================= */

    /// Mirrors ERC1155Trade: inactive states are 0/1, active 2/3.
    enum OrderType {
        BUY_INACTIVE,
        SELL_INACTIVE,
        BUY_ACTIVE,
        SELL_ACTIVE
    }

    /* ============================= STRUCTS ============================= */

    struct Order {
        address maker;              // creator of the order
        address proposedTo;         // optional counterparty restriction
        OrderType orderType;        // BUY_ACTIVE / SELL_ACTIVE or inactive variants
        uint256[] tokenIds;         // ERC1155 ids included in the order
        uint256[] remaining;        // remaining fillable amounts per tokenId
        address paymentToken;       // ERC20 used for settlement
        uint256[] pricePerUnit;     // price per unit per tokenId
        uint256 discount;           // flat discount applied when threshold met
        uint256 discountThreshold;  // amount required to get discount
    }
}
