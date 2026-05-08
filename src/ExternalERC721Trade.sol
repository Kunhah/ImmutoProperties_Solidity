// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { ReferralSystem } from "./Referral.sol";
import { RealStateLib } from "./RealStateLib.sol";

/**
 * @title ExternalERC721Trade
 * @notice Orderbook for trading existing ERC721 tokens against a payment ERC20.
 * @dev Supports batch listings with per-token prices, partial fills via amount flags (0/1).
 */
contract ExternalERC721Trade is ReferralSystem, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /* ============================= STRUCTS ============================= */

    struct Order {
        address maker;                      // order creator
        address proposedTo;                 // optional counterparty restriction
        address tokenContract;              // ERC721 collection
        address paymentToken;               // ERC20 used for payment
        RealStateLib.OrderType orderType;   // BUY_ACTIVE / SELL_ACTIVE (+ inactive)
        uint256[] tokenIds;                 // token IDs in the order
        uint256[] remaining;                // 1 if still available/unfilled, 0 if filled
        uint256[] pricePerToken;            // per token id price in payment token
        uint256 discount;                   // flat discount in payment token
        uint256 discountThreshold;          // number of tokens required for discount
    }

    /* ============================= CONSTANTS ============================= */

    uint256 public constant DIVIDER = 1_000_000;

    /* ============================= STORAGE ============================= */

    uint256 public fee = 27_500;
    address public feeReceiver;
    Order[] public orders;

    /* ============================= EVENTS ============================= */

    event OrderCreated(uint256 indexed id, address indexed maker, RealStateLib.OrderType orderType, address tokenContract);
    event OrderCancelled(uint256 indexed id);
    event OrderReactivated(uint256 indexed id);
    event OrderFilled(uint256 indexed id, address indexed filler, uint256[] amounts, uint256 totalPaid);

    constructor(address _feeReceiver) {
        feeReceiver = _feeReceiver;
    }

    /* ============================= CREATE ORDER ============================= */

    function createOrder(
        address proposedTo,
        address tokenContract,
        uint256[] calldata tokenIds,
        uint256[] calldata amounts,
        address paymentToken,
        RealStateLib.OrderType orderType,
        uint256[] calldata pricePerToken,
        uint256 discount,
        uint256 discountThreshold
    ) external returns (uint256 id) {
        if (tokenIds.length != amounts.length) revert RealStateLib.InvalidArrayLength();
        if (tokenIds.length != pricePerToken.length) revert RealStateLib.InvalidArrayLength();
        if (orderType != RealStateLib.OrderType.BUY_ACTIVE && orderType != RealStateLib.OrderType.SELL_ACTIVE) {
            revert RealStateLib.InvalidOrderType();
        }

        // For ERC721, each amount must be 1
        for (uint256 i; i < amounts.length; i++) {
            if (amounts[i] != 1) revert RealStateLib.InvalidOrderType();
        }

        if (orderType == RealStateLib.OrderType.SELL_ACTIVE) {
            for (uint256 i; i < tokenIds.length; i++) {
                if (IERC721(tokenContract).ownerOf(tokenIds[i]) != msg.sender) {
                    revert RealStateLib.NotEnoughRemaining(0, 1);
                }
            }
        }

        orders.push(
            Order({
                maker: msg.sender,
                proposedTo: proposedTo,
                tokenContract: tokenContract,
                paymentToken: paymentToken,
                orderType: orderType,
                tokenIds: tokenIds,
                remaining: amounts,
                pricePerToken: pricePerToken,
                discount: discount,
                discountThreshold: discountThreshold
            })
        );

        id = orders.length - 1;
        emit OrderCreated(id, msg.sender, orderType, tokenContract);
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

    function fillOrder(uint256 orderId, uint256[] calldata amounts) external nonReentrant {
        if (orderId >= orders.length) revert RealStateLib.InvalidOrderId();

        Order storage o = orders[orderId];
        if (amounts.length != o.tokenIds.length) revert RealStateLib.InvalidArrayLength();
        if (uint8(o.orderType) <= 1) revert RealStateLib.InvalidOrderType(); // must be active
        if (msg.sender == o.maker) revert RealStateLib.CannotTradeWithSelf();
        if (o.proposedTo != address(0) && o.proposedTo != msg.sender) revert RealStateLib.CannotTradeWithSelf();

        uint256 totalBought;
        uint256 totalPayment;

        for (uint256 i; i < amounts.length; i++) {
            uint256 want = amounts[i];
            if (want == 0) continue;
            if (want != 1) revert RealStateLib.InvalidOrderType();
            if (o.remaining[i] < want) revert RealStateLib.NotEnoughRemaining(o.remaining[i], want);

            // For BUY orders the filler must own the token
            if (o.orderType == RealStateLib.OrderType.BUY_ACTIVE) {
                if (IERC721(o.tokenContract).ownerOf(o.tokenIds[i]) != msg.sender) {
                    revert RealStateLib.NotEnoughRemaining(0, want);
                }
            }

            o.remaining[i] = 0;
            totalBought += want;
            totalPayment += o.pricePerToken[i];
        }

        if (totalBought == 0) revert RealStateLib.ZeroAmount();

        if (totalBought >= o.discountThreshold && o.discount > 0) {
            require(totalPayment >= o.discount, "Discount exceeds total");
            totalPayment -= o.discount;
        }

        uint256 protocolShare = totalPayment * fee / DIVIDER;
        address payer = msg.sender;

        if (o.orderType == RealStateLib.OrderType.SELL_ACTIVE) {
            IERC20(o.paymentToken).safeTransferFrom(msg.sender, o.maker, totalPayment - protocolShare);
            for (uint256 i; i < amounts.length; i++) {
                if (amounts[i] == 0) continue;
                IERC721(o.tokenContract).safeTransferFrom(o.maker, msg.sender, o.tokenIds[i]);
            }
        } else {
            payer = o.maker;
            IERC20(o.paymentToken).safeTransferFrom(o.maker, msg.sender, totalPayment - protocolShare);
            for (uint256 i; i < amounts.length; i++) {
                if (amounts[i] == 0) continue;
                IERC721(o.tokenContract).safeTransferFrom(msg.sender, o.maker, o.tokenIds[i]);
            }
        }

        uint256 distributedAmount = distributeReferralRewards(payer, o.paymentToken, protocolShare);
        IERC20(o.paymentToken).safeTransferFrom(payer, feeReceiver, protocolShare - distributedAmount);

        bool finished = true;
        for (uint256 i; i < o.remaining.length; i++) {
            if (o.remaining[i] > 0) {
                finished = false;
                break;
            }
        }
        if (finished) {
            o.orderType = RealStateLib.OrderType(uint8(o.orderType) - 2);
        }

        emit OrderFilled(orderId, msg.sender, amounts, totalPayment);
    }

    /* ============================= VIEWS ============================= */

    function getOrder(uint256 id) external view returns (Order memory) {
        return orders[id];
    }

    function totalOrders() external view returns (uint256) {
        return orders.length;
    }
}
