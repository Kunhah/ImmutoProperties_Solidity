// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { ReferralSystem } from "./Referral.sol";
import { RealStateLib } from "./RealStateLib.sol";

/**
 * @title ExternalERC20Trade
 * @notice Orderbook for trading existing ERC20 tokens against a payment ERC20.
 * @dev Mirrors ERC1155Trade semantics (BUY/SELL, discount, proposedTo).
 */
contract ExternalERC20Trade is ReferralSystem, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /* ============================= STRUCTS ============================= */

    struct Order {
        address maker;                      // order creator
        address proposedTo;                 // optional counterparty restriction
        address baseToken;                  // ERC20 being bought or sold
        address paymentToken;               // ERC20 used for payment
        RealStateLib.OrderType orderType;   // BUY_ACTIVE / SELL_ACTIVE (+ inactive)
        uint256 remaining;                  // remaining baseToken amount
        uint256 pricePerUnit;               // price in paymentToken per 1 baseToken unit
        uint256 discount;                   // flat discount in paymentToken
        uint256 discountThreshold;          // baseToken amount threshold to apply discount
    }

    /* ============================= CONSTANTS ============================= */

    uint256 public constant DIVIDER = 1_000_000;

    /* ============================= STORAGE ============================= */

    uint256 public fee = 27_500;
    address public feeReceiver;
    Order[] public orders;

    /* ============================= EVENTS ============================= */

    event OrderCreated(uint256 indexed id, address indexed maker, RealStateLib.OrderType orderType, address baseToken);
    event OrderCancelled(uint256 indexed id);
    event OrderReactivated(uint256 indexed id);
    event OrderFilled(uint256 indexed id, address indexed filler, uint256 amount, uint256 totalPaid);

    constructor(address _feeReceiver) {
        feeReceiver = _feeReceiver;
    }

    /* ============================= CREATE ORDER ============================= */

    function createOrder(
        address proposedTo,
        address baseToken,
        uint256 amount,
        address paymentToken,
        RealStateLib.OrderType orderType,
        uint256 pricePerUnit,
        uint256 discount,
        uint256 discountThreshold
    ) external returns (uint256 id) {
        if (orderType != RealStateLib.OrderType.BUY_ACTIVE && orderType != RealStateLib.OrderType.SELL_ACTIVE) {
            revert RealStateLib.InvalidOrderType();
        }
        if (amount == 0) revert RealStateLib.ZeroAmount();
        if (pricePerUnit == 0) revert RealStateLib.ZeroAmount();

        // For SELL orders, maker must have the base tokens
        if (orderType == RealStateLib.OrderType.SELL_ACTIVE) {
            uint256 balance = IERC20(baseToken).balanceOf(msg.sender);
            if (balance < amount) revert RealStateLib.NotEnoughRemaining(balance, amount);
        }

        orders.push(
            Order({
                maker: msg.sender,
                proposedTo: proposedTo,
                baseToken: baseToken,
                paymentToken: paymentToken,
                orderType: orderType,
                remaining: amount,
                pricePerUnit: pricePerUnit,
                discount: discount,
                discountThreshold: discountThreshold
            })
        );

        id = orders.length - 1;
        emit OrderCreated(id, msg.sender, orderType, baseToken);
    }

    /* ============================= CANCEL / REACTIVATE ============================= */

    function cancelOrder(uint256 orderId) external {
        if (orderId >= orders.length) revert RealStateLib.InvalidOrderId();

        Order storage o = orders[orderId];
        if (msg.sender != o.maker && msg.sender != o.proposedTo) {
            revert RealStateLib.NotTheOrderIssuer(o.maker, msg.sender);
        }
        if (uint8(o.orderType) <= 1) revert RealStateLib.InvalidOrderType();

        o.orderType = RealStateLib.OrderType(uint8(o.orderType) - 2);

        emit OrderCancelled(orderId);
    }

    function reactivateOrder(uint256 orderId) external {
        if (orderId >= orders.length) revert RealStateLib.InvalidOrderId();

        Order storage o = orders[orderId];
        if (msg.sender != o.maker) revert RealStateLib.NotTheOrderIssuer(o.maker, msg.sender);
        if (uint8(o.orderType) >= 2) revert RealStateLib.InvalidOrderType();

        o.orderType = RealStateLib.OrderType(uint8(o.orderType) + 2);

        emit OrderReactivated(orderId);
    }

    /* ============================= FILL ORDER ============================= */

    function fillOrder(uint256 orderId, uint256 amount) external nonReentrant {
        if (orderId >= orders.length) revert RealStateLib.InvalidOrderId();

        Order storage o = orders[orderId];
        if (uint8(o.orderType) <= 1) revert RealStateLib.InvalidOrderType();
        if (msg.sender == o.maker) revert RealStateLib.CannotTradeWithSelf();
        if (o.proposedTo != address(0) && o.proposedTo != msg.sender) revert RealStateLib.CannotTradeWithSelf();
        if (amount == 0) revert RealStateLib.ZeroAmount();
        if (o.remaining < amount) revert RealStateLib.NotEnoughRemaining(o.remaining, amount);

        o.remaining -= amount;

        uint256 totalPayment = amount * o.pricePerUnit;
        if (amount >= o.discountThreshold && o.discount > 0) {
            require(totalPayment >= o.discount, "Discount exceeds total");
            totalPayment -= o.discount;
        }

        uint256 protocolShare = totalPayment * fee / DIVIDER;
        address payer = msg.sender;

        if (o.orderType == RealStateLib.OrderType.SELL_ACTIVE) {
            IERC20(o.paymentToken).safeTransferFrom(msg.sender, o.maker, totalPayment - protocolShare);
            IERC20(o.baseToken).safeTransferFrom(o.maker, msg.sender, amount);
        } else {
            payer = o.maker;
            IERC20(o.paymentToken).safeTransferFrom(o.maker, msg.sender, totalPayment - protocolShare);
            IERC20(o.baseToken).safeTransferFrom(msg.sender, o.maker, amount);
        }

        uint256 distributedAmount = distributeReferralRewards(payer, o.paymentToken, protocolShare);
        IERC20(o.paymentToken).safeTransferFrom(payer, feeReceiver, protocolShare - distributedAmount);

        if (o.remaining == 0) {
            o.orderType = RealStateLib.OrderType(uint8(o.orderType) - 2);
        }

        emit OrderFilled(orderId, msg.sender, amount, totalPayment);
    }

    /* ============================= VIEWS ============================= */

    function getOrder(uint256 id) external view returns (Order memory) {
        return orders[id];
    }

    function totalOrders() external view returns (uint256) {
        return orders.length;
    }
}
