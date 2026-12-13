// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ReferralSystem} from "./Referral.sol";

/**
 * @title ERC721Trade
 * @notice ERC721 collection with built-in BUY/SELL orderbook (mirrors ERC1155Trade semantics for NFTs).
 */
contract ERC721Trade is ERC721, Ownable, ReferralSystem, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /* ============================= ERRORS ============================= */

    error InvalidOrderId();
    error InvalidOrderType();
    error NotOrderOwner();
    error NotEnoughRemaining(uint256 remaining, uint256 requested);
    error ZeroAmount();
    error CannotTradeWithSelf();

    /* ============================= ENUMS ============================= */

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
        uint256[] tokenIds; // tokenIds involved
        uint256[] remaining; // 1 if still available, 0 if filled
        address paymentToken; // ERC20 used for payment
        uint256[] pricePerToken; // per-token price
        uint256 discount; // flat discount
        uint256 discountThreshold; // number of tokens needed for discount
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
    event OrderFilled(uint256 indexed id, address indexed filler, uint256[] amounts, uint256 totalPaid);

    constructor(string memory name_, string memory symbol_, address _feeReceiver)
        ERC721(name_, symbol_)
        Ownable(msg.sender)
    {
        feeReceiver = _feeReceiver;
    }

    /* ============================= MINT ============================= */

    function mint(address to, uint256 tokenId) external onlyOwner {
        _mint(to, tokenId);
    }

    /* ============================= CREATE ORDER ============================= */

    function createOrder(
        address proposedTo,
        uint256[] calldata tokenIds,
        uint256[] calldata amounts,
        address paymentToken,
        OrderType orderType,
        uint256[] calldata pricePerToken,
        uint256 discount,
        uint256 discountThreshold
    ) external returns (uint256 id) {
        if (tokenIds.length != amounts.length) revert InvalidOrderType();
        if (tokenIds.length != pricePerToken.length) revert InvalidOrderType();
        if (orderType != OrderType.BUY_ACTIVE && orderType != OrderType.SELL_ACTIVE) revert InvalidOrderType();

        for (uint256 i; i < amounts.length; i++) {
            if (amounts[i] != 1) revert InvalidOrderType();
        }

        if (orderType == OrderType.SELL_ACTIVE) {
            for (uint256 i; i < tokenIds.length; i++) {
                if (ownerOf(tokenIds[i]) != msg.sender) revert NotEnoughRemaining(0, 1);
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
                pricePerToken: pricePerToken,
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

    function fillOrder(uint256 orderId, uint256[] calldata amounts) external nonReentrant {
        if (orderId >= orders.length) revert InvalidOrderId();

        Order storage o = orders[orderId];
        if (amounts.length != o.tokenIds.length) revert InvalidOrderType();
        if (uint8(o.orderType) <= 1) revert InvalidOrderType();
        if (msg.sender == o.maker) revert CannotTradeWithSelf();
        if (o.proposedTo != address(0) && o.proposedTo != msg.sender) revert CannotTradeWithSelf();

        uint256 totalBought;
        uint256 totalPayment;

        for (uint256 i; i < amounts.length; i++) {
            uint256 want = amounts[i];
            if (want == 0) continue;
            if (want != 1) revert InvalidOrderType();
            if (o.remaining[i] < want) revert NotEnoughRemaining(o.remaining[i], want);

            if (o.orderType == OrderType.BUY_ACTIVE) {
                if (ownerOf(o.tokenIds[i]) != msg.sender) revert NotEnoughRemaining(0, want);
            }

            o.remaining[i] = 0;
            totalBought += want;
            totalPayment += o.pricePerToken[i];
        }

        if (totalBought == 0) revert ZeroAmount();

        if (totalBought >= o.discountThreshold && o.discount > 0) {
            require(totalPayment >= o.discount, "Discount exceeds total");
            totalPayment -= o.discount;
            o.discount = 0; // a flat discount applies once per order
        }

        uint256 protocolShare = totalPayment * fee / DIVIDER;
        address payer = msg.sender;

        if (o.orderType == OrderType.SELL_ACTIVE) {
            IERC20(o.paymentToken).safeTransferFrom(msg.sender, o.maker, totalPayment - protocolShare);
            for (uint256 i; i < amounts.length; i++) {
                if (amounts[i] == 0) continue;
                _transfer(o.maker, msg.sender, o.tokenIds[i]);
            }
        } else {
            payer = o.maker;
            IERC20(o.paymentToken).safeTransferFrom(o.maker, msg.sender, totalPayment - protocolShare);
            for (uint256 i; i < amounts.length; i++) {
                if (amounts[i] == 0) continue;
                _transfer(msg.sender, o.maker, o.tokenIds[i]);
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
            o.orderType = OrderType(uint8(o.orderType) - 2);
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
