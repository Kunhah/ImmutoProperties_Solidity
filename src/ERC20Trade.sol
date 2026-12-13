// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ReferralSystem} from "./Referral.sol";

/**
 * @title ERC20Trade
 * @notice ERC20 token with built-in BUY/SELL orderbook (similar to ERC1155Trade but single fungible asset).
 */
contract ERC20Trade is ERC20, Ownable, ReferralSystem, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /* ============================= ERRORS ============================= */

    error InvalidOrderId();
    error InvalidOrderType();
    error NotOrderOwner();
    error NotEnoughRemaining(uint256 remaining, uint256 requested);
    error ZeroAmount();
    error CannotTradeWithSelf();

    /* ============================= ENUMS ============================= */

    /// 0 = CANCELLED BUY, 1 = CANCELLED SELL, 2 = ACTIVE BUY, 3 = ACTIVE SELL
    enum OrderType {
        BUY_INACTIVE,
        SELL_INACTIVE,
        BUY_ACTIVE,
        SELL_ACTIVE
    }

    /* ============================= STRUCT ============================= */

    struct Order {
        address maker;
        address proposedTo; // optional counterparty restriction
        OrderType orderType;
        uint256 remaining; // amount of ERC20 tokens to buy/sell
        address paymentToken; // ERC20 used for payment
        uint256 pricePerUnit; // paymentToken per 1 unit of this ERC20
        uint256 discount; // flat discount
        uint256 discountThreshold; // threshold in token units to apply discount
    }

    /* ============================ CONSTANTS ============================ */

    uint256 public constant DIVIDER = 1_000_000;

    /* ============================= STORAGE ============================= */

    uint256 public fee = 27_500;
    address public feeReceiver;
    Order[] public orders;

    /* ============================= EVENTS ============================= */

    event OrderCreated(uint256 indexed id, address indexed maker, OrderType orderType);
    event OrderCancelled(uint256 indexed id);
    event OrderReactivated(uint256 indexed id);
    event OrderFilled(uint256 indexed id, address indexed filler, uint256 amount, uint256 totalPaid);

    constructor(string memory name_, string memory symbol_, address _feeReceiver)
        ERC20(name_, symbol_)
        Ownable(msg.sender)
    {
        feeReceiver = _feeReceiver;
    }

    /* ============================= MINT ============================= */

    function mint(address to, uint256 amount) external onlyOwner {
        _mint(to, amount);
    }

    /* ============================= CREATE ORDER ============================= */

    function createOrder(
        address proposedTo,
        uint256 amount,
        address paymentToken,
        OrderType orderType,
        uint256 pricePerUnit,
        uint256 discount,
        uint256 discountThreshold
    ) external returns (uint256 id) {
        if (orderType != OrderType.BUY_ACTIVE && orderType != OrderType.SELL_ACTIVE) {
            revert InvalidOrderType();
        }
        if (amount == 0) revert ZeroAmount();
        if (pricePerUnit == 0) revert ZeroAmount();

        if (orderType == OrderType.SELL_ACTIVE) {
            uint256 bal = balanceOf(msg.sender);
            if (bal < amount) revert NotEnoughRemaining(bal, amount);
        }

        orders.push(
            Order({
                maker: msg.sender,
                proposedTo: proposedTo,
                orderType: orderType,
                remaining: amount,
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

        o.orderType = OrderType(uint8(o.orderType) - 2);
        emit OrderCancelled(orderId);
    }

    function reactivateOrder(uint256 orderId) external {
        if (orderId >= orders.length) revert InvalidOrderId();

        Order storage o = orders[orderId];
        if (msg.sender != o.maker) revert NotOrderOwner();
        if (uint8(o.orderType) >= 2) revert InvalidOrderType();

        o.orderType = OrderType(uint8(o.orderType) + 2);
        emit OrderReactivated(orderId);
    }

    /* ============================= FILL ORDER ============================= */

    function fillOrder(uint256 orderId, uint256 amount) external nonReentrant {
        if (orderId >= orders.length) revert InvalidOrderId();

        Order storage o = orders[orderId];
        if (uint8(o.orderType) <= 1) revert InvalidOrderType();
        if (msg.sender == o.maker) revert CannotTradeWithSelf();
        if (o.proposedTo != address(0) && o.proposedTo != msg.sender) revert CannotTradeWithSelf();
        if (amount == 0) revert ZeroAmount();
        if (o.remaining < amount) revert NotEnoughRemaining(o.remaining, amount);

        o.remaining -= amount;

        uint256 totalPayment = amount * o.pricePerUnit;
        if (amount >= o.discountThreshold && o.discount > 0) {
            require(totalPayment >= o.discount, "Discount exceeds total");
            totalPayment -= o.discount;
            o.discount = 0; // a flat discount applies once per order
        }

        uint256 protocolShare = totalPayment * fee / DIVIDER;
        address payer = msg.sender;

        if (o.orderType == OrderType.SELL_ACTIVE) {
            IERC20(o.paymentToken).safeTransferFrom(msg.sender, o.maker, totalPayment - protocolShare);
            _transfer(o.maker, msg.sender, amount);
        } else {
            payer = o.maker;
            IERC20(o.paymentToken).safeTransferFrom(o.maker, msg.sender, totalPayment - protocolShare);
            _transfer(msg.sender, o.maker, amount);
        }

        uint256 distributedAmount = distributeReferralRewards(payer, o.paymentToken, protocolShare);
        IERC20(o.paymentToken).safeTransferFrom(payer, feeReceiver, protocolShare - distributedAmount);

        if (o.remaining == 0) {
            o.orderType = OrderType(uint8(o.orderType) - 2);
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
