// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC1155} from "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ReferralSystem} from "./Referral.sol";

/**
 * @title ERC1155Trade
 * @notice Two-sided order book for ERC1155 assets with partial fills and discounts.
 * @dev Compatible with ANY ERC1155 token collection.
 */
contract ERC1155Trade is ERC1155, Ownable, ReferralSystem, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /* ============================= ERRORS ============================= */

    error InvalidOrderId();
    error InvalidArrayLength();
    error InvalidOrderType();
    error NotOrderOwner();
    error NotEnoughRemaining(uint256 remaining, uint256 requested);
    error ZeroAmount();
    error CannotTradeWithSelf();

    /* ============================= ENUMS ============================= */

    /// 0 = CANCELLED BUY
    /// 1 = CANCELLED SELL
    /// 2 = ACTIVE BUY
    /// 3 = ACTIVE SELL
    enum OrderType {
        BUY_INACTIVE,
        SELL_INACTIVE,
        BUY_ACTIVE,
        SELL_ACTIVE
    }

    /* ============================= STRUCT ============================= */

    struct Order {
        address maker; // creator of the order
        address proposedTo; // who the order is intended for, address(0) for anyone
        OrderType orderType; // BUY_ACTIVE, SELL_ACTIVE, or inactive states
        uint256[] tokenIds; // token IDs involved in this order
        uint256[] remaining; // remaining amounts required or available
        address paymentToken; // ERC20 used to settle
        uint256[] pricePerUnit; // individual price per tokenId
        uint256 discount; // flat discount
        uint256 discountThreshold; // amount required to get discount
    }

    /* ============================ CONSTANTS ============================ */

    uint256 public constant DIVIDER = 1_000_000;

    /* ============================= STORAGE ============================= */

    uint256 public fee = 27_500;

    Order[] public orders;

    address public receiver;

    /* ============================= EVENTS ============================= */

    event OrderCreated(uint256 indexed id, address indexed maker, OrderType orderType);
    event OrderCancelled(uint256 indexed id);
    event OrderReactivated(uint256 indexed id);
    event OrderFilled(uint256 indexed id, address indexed filler, uint256[] amounts, uint256 totalPaid);

    /* ============================= CONSTRUCTOR ============================= */

    constructor(string memory uri_, address _receiver) ERC1155(uri_) Ownable(msg.sender) {
        receiver = _receiver;
    }

    function mint(address to, uint256 id, uint256 amount) external onlyOwner {
        _mint(to, id, amount, "");
    }

    /* ============================= CREATE ORDER ============================= */

    function createOrder(
        address proposedTo,
        uint256[] calldata tokenIds,
        uint256[] calldata amounts,
        address paymentToken,
        OrderType orderType,
        uint256[] calldata pricePerUnit,
        uint256 discount,
        uint256 discountThreshold
    ) external returns (uint256 id) {
        if (tokenIds.length != amounts.length) revert InvalidArrayLength();
        if (tokenIds.length != pricePerUnit.length) revert InvalidArrayLength();
        if (orderType != OrderType.BUY_ACTIVE && orderType != OrderType.SELL_ACTIVE) {
            revert InvalidOrderType();
        }

        // If SELL order, maker must own the tokens
        if (orderType == OrderType.SELL_ACTIVE) {
            for (uint256 i; i < tokenIds.length; i++) {
                if (balanceOf(msg.sender, tokenIds[i]) < amounts[i]) {
                    revert NotEnoughRemaining(balanceOf(msg.sender, tokenIds[i]), amounts[i]);
                }
            }
        }

        orders.push(
            Order({
                maker: msg.sender,
                proposedTo: proposedTo,
                orderType: orderType,
                tokenIds: tokenIds,
                remaining: amounts,
                paymentToken: paymentToken,
                pricePerUnit: pricePerUnit,
                discount: discount,
                discountThreshold: discountThreshold
            })
        );

        id = orders.length - 1;
        emit OrderCreated(id, msg.sender, orderType);
    }

    /* ============================= CANCEL / REACTIVATE ============================= */

    function cancelOrder(uint256 orderId) external {
        if (orderId >= orders.length) revert InvalidOrderId();

        Order storage o = orders[orderId];
        if (msg.sender != o.maker && msg.sender != o.proposedTo) revert NotOrderOwner();
        if (uint8(o.orderType) <= 1) revert InvalidOrderType();

        // ACTIVE → INACTIVE
        o.orderType = OrderType(uint8(o.orderType) - 2);

        emit OrderCancelled(orderId);
    }

    function reactivateOrder(uint256 orderId) external {
        if (orderId >= orders.length) revert InvalidOrderId();

        Order storage o = orders[orderId];
        if (msg.sender != o.maker) revert NotOrderOwner();
        if (uint8(o.orderType) >= 2) revert InvalidOrderType();

        // INACTIVE → ACTIVE
        o.orderType = OrderType(uint8(o.orderType) + 2);

        emit OrderReactivated(orderId);
    }

    /* ============================= FILL ORDER ============================= */

    /**
     * @notice Partial fill allowed. Caller chooses amounts.
     */
    function fillOrder(uint256 orderId, uint256[] calldata amounts) external nonReentrant {
        if (orderId >= orders.length) revert InvalidOrderId();

        Order storage o = orders[orderId];
        if (amounts.length != o.tokenIds.length) revert InvalidArrayLength();
        if (uint8(o.orderType) <= 1) revert InvalidOrderType(); // must be active
        if (msg.sender == o.maker) revert CannotTradeWithSelf();
        if (o.proposedTo != address(0) && o.proposedTo != msg.sender) revert CannotTradeWithSelf();

        uint256 totalBought = 0;
        uint256 totalPayment = 0;

        // Check remaining validity & accumulate price
        for (uint256 i; i < amounts.length; i++) {
            uint256 want = amounts[i];
            if (want == 0) continue;
            if (o.remaining[i] < want) revert NotEnoughRemaining(o.remaining[i], want);

            o.remaining[i] -= want;

            totalBought += want;
            totalPayment += want * o.pricePerUnit[i];
        }

        if (totalBought == 0) revert ZeroAmount();

        // Discount logic
        if (totalBought >= o.discountThreshold) {
            require(totalPayment >= o.discount, "Discount exceeds total");
            totalPayment -= o.discount;
            o.discount = 0; // a flat discount applies once per order
        }

        uint256 protocolShare = totalPayment * fee / DIVIDER;

        address payer = msg.sender;

        // Process transfer depending on order type
        if (o.orderType == OrderType.SELL_ACTIVE) {
            IERC20(o.paymentToken).safeTransferFrom(msg.sender, o.maker, totalPayment - protocolShare);
            _safeBatchTransferFrom(o.maker, msg.sender, o.tokenIds, amounts, "");
        } else {
            payer = o.maker;
            IERC20(o.paymentToken).safeTransferFrom(o.maker, msg.sender, totalPayment - protocolShare);
            _safeBatchTransferFrom(msg.sender, o.maker, o.tokenIds, amounts, "");
        }

        // Distribute protocol fee to the affiliates
        uint256 distributedAmount = distributeReferralRewards(payer, o.paymentToken, protocolShare);

        // Transfer protocol fee to protocol
        IERC20(o.paymentToken).safeTransferFrom(payer, receiver, protocolShare - distributedAmount);

        // Auto-close if fully filled
        bool finished = true;
        for (uint256 i; i < o.remaining.length; i++) {
            if (o.remaining[i] > 0) {
                finished = false;
                break;
            }
        }
        if (finished) {
            o.orderType = OrderType(uint8(o.orderType) - 2); // → INACTIVE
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

    /**
     * @notice Get balance and allowance relevant to an order (helper)
     * For SELL orders returns remaining real_state; for BUY returns payment token balance and allowance of buyer
     */
    function getBalanceAndAllowance(uint256 orderId)
        external
        view
        returns (uint256[] memory balance, uint256 allowance)
    {
        require(orderId < orders.length, "invalid order id");
        Order storage order = orders[orderId];
        if (order.orderType == OrderType.SELL_ACTIVE) {
            // return remaining units and effectively max allowance for payment (buyer side unknown)
            return (order.remaining, type(uint256).max);
        } else if (order.orderType == OrderType.BUY_ACTIVE) {
            // return payment token balance and allowance for buyer (order.from)
            uint256[] memory bal = new uint256[](1);
            bal[0] = IERC20(order.paymentToken).balanceOf(order.maker);
            uint256 alw = IERC20(order.paymentToken).allowance(order.maker, address(this));
            return (bal, alw);
        } else {
            uint256[] memory empty = new uint256[](0);
            return (empty, 0);
        }
    }
}
