// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC1155} from "@openzeppelin/contracts/token/ERC1155/ERC1155.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {RealStateLib} from "./RealStateLib.sol";
import {IIdentityRegistry} from "./IIdentityRegistry.sol";
import {ITransferCompliance} from "./ITransferCompliance.sol";

/*
ERC3643CompliantTokenWithMarketplace.sol

- ERC20 token with ERC-3643-like behavior: KYC enforcement via on-chain IdentityRegistry
  and optional TransferCompliance (Tokeny/T-REX style transfer manager).
- Marketplace built into the token contract to list token sell offers and let buyers
  purchase using an ERC20 payment token (escrows token amounts on listing).
- Functions fused/cleaned from user's snippets.

Warnings:
- Educational POC. NOT AUDITED. Do tests & audit before production.
- IdentityRegistry should be updated by a trusted off-chain KYC provider/oracle.
*/

/*
ERC1155TokenizedMarketplace.sol

- ERC-1155 token (each id = property) with light ERC-3643-like KYC enforcement
  via IdentityRegistry and optional TransferCompliance module.
- Orderbook supporting BUY and SELL orders, partial fills, discount thresholds, auto-cancel.
- POC: not audited. Replace IdentityRegistry with a production KYC oracle for real usage.
*/

contract ERC3643CompliantTokenizedMarketplace is ERC1155, AccessControl, Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");

    IIdentityRegistry public registry;
    ITransferCompliance public complianceModule;
    bool public enforceIdentity = true;

    // Orders array (orderbook)
    RealStateLib.Order[] public orders;

    // Events
    event IdentityRegistryChanged(address indexed previous, address indexed current);
    event ComplianceModuleChanged(address indexed previous, address indexed current);
    event EnforceIdentitySet(bool enabled);

    event Minted(address indexed to, uint256 indexed id, uint256 amount);
    event Burned(address indexed from, uint256 indexed id, uint256 amount);

    event OrderCreated(uint256 indexed id, address indexed maker, RealStateLib.OrderType orderType);
    event OrderCancelled(uint256 indexed id);
    event OrderReactivated(uint256 indexed id);
    event OrderFilled(uint256 indexed id, address indexed filler, uint256[] amounts, uint256 totalPaid);

    constructor(string memory uri_, address admin, address identityRegistryAddress) ERC1155(uri_) Ownable(admin) {
        require(admin != address(0), "admin=0");
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(MINTER_ROLE, admin);

        if (identityRegistryAddress != address(0)) {
            registry = IIdentityRegistry(identityRegistryAddress);
            emit IdentityRegistryChanged(address(0), identityRegistryAddress);
        }
    }

    // ---------------- Admin ----------------

    function setIdentityRegistry(address newRegistry) external onlyRole(DEFAULT_ADMIN_ROLE) {
        address previous = address(registry);
        registry = IIdentityRegistry(newRegistry);
        emit IdentityRegistryChanged(previous, newRegistry);
    }

    function setComplianceModule(address newModule) external onlyRole(DEFAULT_ADMIN_ROLE) {
        address previous = address(complianceModule);
        complianceModule = ITransferCompliance(newModule);
        emit ComplianceModuleChanged(previous, newModule);
    }

    function setEnforceIdentity(bool enabled) external onlyRole(DEFAULT_ADMIN_ROLE) {
        enforceIdentity = enabled;
        emit EnforceIdentitySet(enabled);
    }

    function grantMinter(address who) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _grantRole(MINTER_ROLE, who);
    }

    function revokeMinter(address who) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _revokeRole(MINTER_ROLE, who);
    }

    // ---------------- Mint / Burn (MINTER_ROLE) ----------------

    function mint(address to, uint256 id, uint256 amount, bytes calldata data) external onlyRole(MINTER_ROLE) {
        if (enforceIdentity && address(registry) != address(0)) {
            require(registry.isVerified(to), "recipient not verified");
        }
        _mint(to, id, amount, data);
        emit Minted(to, id, amount);
    }

    function burn(address from, uint256 id, uint256 amount) external onlyRole(MINTER_ROLE) {
        _burn(from, id, amount);
        emit Burned(from, id, amount);
    }

    // ---------------- ERC-3643-like compliance hook ----------------

    function _update(address from, address to, uint256[] memory ids, uint256[] memory values)
        internal
        virtual
        override
    {
        if (enforceIdentity && address(registry) != address(0) && from != address(0) && to != address(0)) {
            require(registry.isVerified(from), "ERC3643: sender not verified");
            require(registry.isVerified(to), "ERC3643: recipient not verified");

            if (address(complianceModule) != address(0)) {
                (bool ok, uint16 reason) = complianceModule.canTransfer(address(this), from, to, ids, values);
                require(ok, string(abi.encodePacked("ERC3643: compliance failed (", _uintToString(reason), ")")));
            }
        }
        super._update(from, to, ids, values);
    }

    function supportsInterface(bytes4 interfaceId) public view virtual override(ERC1155, AccessControl) returns (bool) {
        return super.supportsInterface(interfaceId);
    }

    // ---------------- Orders (marketplace) ----------------

    /**
     * @notice Create a new order (SELL or BUY)
     * @dev Mirrors ERC1155Trade with optional KYC enforcement on the maker.
     */
    function createOrder(
        address proposedTo,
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

        if (enforceIdentity && address(registry) != address(0)) {
            require(registry.isVerified(msg.sender), "maker not verified");
        }

        // For SELL orders ensure maker owns sufficient balances
        if (orderType == RealStateLib.OrderType.SELL_ACTIVE) {
            for (uint256 i; i < tokenIds.length; i++) {
                uint256 balance = balanceOf(msg.sender, tokenIds[i]);
                if (balance < amounts[i]) revert RealStateLib.NotEnoughRemaining(balance, amounts[i]);
            }
        }

        orders.push(
            RealStateLib.Order({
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

    function getOrder(uint256 orderId) external view returns (RealStateLib.Order memory) {
        require(orderId < orders.length, "invalid order id");
        return orders[orderId];
    }

    function totalOrders() external view returns (uint256) {
        return orders.length;
    }

    function cancelOrder(uint256 orderId) external {
        require(orderId < orders.length, "invalid order id");
        RealStateLib.Order storage order = orders[orderId];
        if (msg.sender != order.maker && msg.sender != order.proposedTo) {
            revert RealStateLib.NotTheOrderIssuer(order.maker, msg.sender);
        }
        if (uint8(order.orderType) <= 1) revert RealStateLib.InvalidOrderType();

        order.orderType = RealStateLib.OrderType(uint8(order.orderType) - 2);
        emit OrderCancelled(orderId);
    }

    function reactivateOrder(uint256 orderId) external {
        require(orderId < orders.length, "invalid order id");
        RealStateLib.Order storage order = orders[orderId];
        if (msg.sender != order.maker) {
            revert RealStateLib.NotTheOrderIssuer(order.maker, msg.sender);
        }
        if (uint8(order.orderType) >= 2) revert RealStateLib.InvalidOrderType();

        order.orderType = RealStateLib.OrderType(uint8(order.orderType) + 2);
        emit OrderReactivated(orderId);
    }

    /**
     * @notice Fill (partially) an order. Amount per token id mirrors ERC1155Trade.
     */
    function fillOrder(uint256 orderId, uint256[] calldata amounts) external nonReentrant {
        require(orderId < orders.length, "invalid order id");
        RealStateLib.Order storage order = orders[orderId];

        if (amounts.length != order.tokenIds.length) revert RealStateLib.InvalidArrayLength();
        if (uint8(order.orderType) <= 1) revert RealStateLib.InvalidOrderType();
        if (order.proposedTo != address(0) && order.proposedTo != msg.sender) {
            revert RealStateLib.CannotTradeWithSelf();
        }
        if (msg.sender == order.maker) revert RealStateLib.CannotTradeWithSelf();

        if (enforceIdentity && address(registry) != address(0)) {
            require(registry.isVerified(order.maker), "maker not verified");
            require(registry.isVerified(msg.sender), "counterparty not verified");
        }

        uint256 totalBought;
        uint256 totalPayment;

        for (uint256 i; i < amounts.length; i++) {
            uint256 want = amounts[i];
            if (want == 0) continue;
            if (order.remaining[i] < want) revert RealStateLib.NotEnoughRemaining(order.remaining[i], want);

            order.remaining[i] -= want;

            totalBought += want;
            totalPayment += want * order.pricePerUnit[i];
        }

        if (totalBought == 0) revert RealStateLib.ZeroAmount();

        if (totalBought >= order.discountThreshold && order.discount > 0) {
            require(totalPayment >= order.discount, "discount too large");
            totalPayment -= order.discount;
            order.discount = 0; // a flat discount applies once per order
        }

        if (order.orderType == RealStateLib.OrderType.SELL_ACTIVE) {
            IERC20(order.paymentToken).safeTransferFrom(msg.sender, order.maker, totalPayment);
            _safeBatchTransferFrom(order.maker, msg.sender, order.tokenIds, amounts, "");
        } else {
            IERC20(order.paymentToken).safeTransferFrom(order.maker, msg.sender, totalPayment);
            safeBatchTransferFrom(msg.sender, order.maker, order.tokenIds, amounts, "");
        }

        emit OrderFilled(orderId, msg.sender, amounts, totalPayment);

        bool finished = true;
        for (uint256 i; i < order.remaining.length; i++) {
            if (order.remaining[i] > 0) {
                finished = false;
                break;
            }
        }

        if (finished) {
            order.orderType = RealStateLib.OrderType(uint8(order.orderType) - 2);
        }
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
        RealStateLib.Order storage order = orders[orderId];
        if (order.orderType == RealStateLib.OrderType.SELL_ACTIVE) {
            return (order.remaining, type(uint256).max);
        } else if (order.orderType == RealStateLib.OrderType.BUY_ACTIVE) {
            uint256[] memory bal = new uint256[](1);
            bal[0] = IERC20(order.paymentToken).balanceOf(order.maker);
            uint256 alw = IERC20(order.paymentToken).allowance(order.maker, address(this));
            return (bal, alw);
        } else {
            uint256[] memory empty = new uint256[](0);
            return (empty, 0);
        }
    }

    // ---------------- Compliance helpers ----------------

    function isCompliantPaymentToken(address tokenAddr) public view returns (bool) {
        // try to detect if token implements identityRegistry() (like compliant ERC20)
        // not necessary for main logic; provided for compatibility checks
        // We can't safely call unknown external contract view functions that may revert; keep simple
        return (tokenAddr != address(0));
    }

    // ---------------- Utilities ----------------

    function _uintToString(uint256 v) internal pure returns (string memory) {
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
