// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC1155} from "@openzeppelin/contracts/token/ERC1155/IERC1155.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ReferralSystem} from "./Referral.sol";
import {RealStateLib} from "./RealStateLib.sol";
import {IIdentityRegistry} from "./IIdentityRegistry.sol";
import {ITransferCompliance} from "./ITransferCompliance.sol";

interface ICompliant1155 {
    function identityRegistry() external view returns (IIdentityRegistry);
    function compliance() external view returns (ITransferCompliance);
}

/**
 * @title ExternalERC3643Trade
 * @notice Orderbook for trading ERC1155 collections that expose ERC3643-style identity/compliance hooks.
 * @dev Works with external compliant collections; enforces registry verification and optional compliance module per order token.
 */
contract ExternalERC3643Trade is ReferralSystem, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /* ============================= STRUCT ============================= */

    struct Order {
        address maker; // creator of the order
        address proposedTo; // optional counterparty restriction
        address tokenContract; // target compliant ERC1155 collection
        RealStateLib.OrderType orderType; // BUY_ACTIVE or SELL_ACTIVE (+ inactive variants)
        uint256[] tokenIds; // token IDs included in the order
        uint256[] remaining; // remaining fillable amounts per tokenId
        address paymentToken; // ERC20 used for settlement
        uint256[] pricePerUnit; // price per unit per tokenId
        uint256 discount; // flat discount
        uint256 discountThreshold; // amount required to get discount
    }

    /* ============================= CONSTANTS ============================= */

    uint256 public constant DIVIDER = 1_000_000;

    /* ============================= STORAGE ============================= */

    uint256 public fee = 27_500;
    address public feeReceiver;
    Order[] public orders;

    /* ============================= EVENTS ============================= */

    event OrderCreated(
        uint256 indexed id, address indexed maker, RealStateLib.OrderType orderType, address indexed tokenContract
    );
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
        uint256[] calldata pricePerUnit,
        uint256 discount,
        uint256 discountThreshold
    ) external returns (uint256 id) {
        if (tokenIds.length != amounts.length) revert RealStateLib.InvalidArrayLength();
        if (tokenIds.length != pricePerUnit.length) revert RealStateLib.InvalidArrayLength();
        if (orderType != RealStateLib.OrderType.BUY_ACTIVE && orderType != RealStateLib.OrderType.SELL_ACTIVE) {
            revert RealStateLib.InvalidOrderType();
        }

        IIdentityRegistry registry = ICompliant1155(tokenContract).identityRegistry();
        if (address(registry) != address(0)) {
            require(registry.isVerified(msg.sender), "maker not verified");
        }

        if (orderType == RealStateLib.OrderType.SELL_ACTIVE) {
            for (uint256 i; i < tokenIds.length; i++) {
                uint256 balance = IERC1155(tokenContract).balanceOf(msg.sender, tokenIds[i]);
                if (balance < amounts[i]) revert RealStateLib.NotEnoughRemaining(balance, amounts[i]);
            }
        }

        orders.push(
            Order({
                maker: msg.sender,
                proposedTo: proposedTo,
                tokenContract: tokenContract,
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

        IIdentityRegistry registry = ICompliant1155(o.tokenContract).identityRegistry();
        if (address(registry) != address(0)) {
            require(registry.isVerified(o.maker), "maker not verified");
            require(registry.isVerified(msg.sender), "filler not verified");
        }

        uint256 totalBought;
        uint256 totalPayment;

        for (uint256 i; i < amounts.length; i++) {
            uint256 want = amounts[i];
            if (want == 0) continue;
            if (o.remaining[i] < want) revert RealStateLib.NotEnoughRemaining(o.remaining[i], want);

            o.remaining[i] -= want;

            totalBought += want;
            totalPayment += want * o.pricePerUnit[i];
        }

        if (totalBought == 0) revert RealStateLib.ZeroAmount();

        if (totalBought >= o.discountThreshold && o.discount > 0) {
            require(totalPayment >= o.discount, "Discount exceeds total");
            totalPayment -= o.discount;
            o.discount = 0; // a flat discount applies once per order
        }

        uint256 protocolShare = totalPayment * fee / DIVIDER;
        address payer = msg.sender;

        if (o.orderType == RealStateLib.OrderType.SELL_ACTIVE) {
            _enforceCompliance(o.tokenContract, o.maker, msg.sender, o.tokenIds, amounts);
            IERC20(o.paymentToken).safeTransferFrom(msg.sender, o.maker, totalPayment - protocolShare);
            IERC1155(o.tokenContract).safeBatchTransferFrom(o.maker, msg.sender, o.tokenIds, amounts, "");
        } else {
            payer = o.maker;
            _enforceCompliance(o.tokenContract, msg.sender, o.maker, o.tokenIds, amounts);
            IERC20(o.paymentToken).safeTransferFrom(o.maker, msg.sender, totalPayment - protocolShare);
            IERC1155(o.tokenContract).safeBatchTransferFrom(msg.sender, o.maker, o.tokenIds, amounts, "");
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

    /* ============================= INTERNALS ============================= */

    function _enforceCompliance(
        address tokenContract,
        address from,
        address to,
        uint256[] memory ids,
        uint256[] memory amounts
    ) internal view {
        address complianceAddr = address(ICompliant1155(tokenContract).compliance());
        if (complianceAddr == address(0)) return;
        (bool ok, uint16 reason) =
            ITransferCompliance(complianceAddr).canTransfer(tokenContract, from, to, ids, amounts);
        require(ok, string(abi.encodePacked("compliance failed: ", _toString(reason))));
    }

    function _toString(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        uint256 j = v;
        uint256 len;
        while (j != 0) len++;
        j /= 10;
        bytes memory bstr = new bytes(len);
        uint256 k = len - 1;
        while (v != 0) {
            bstr[k--] = bytes1(uint8(48 + v % 10));
            v /= 10;
        }
        return string(bstr);
    }
}
