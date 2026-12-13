// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC20Trade} from "../src/ERC20Trade.sol";
import {ERC1155Trade} from "../src/ERC1155Trade.sol";
import {IdentityRegistry} from "../src/IdentityRegistry.sol";
import {ERC3643CompliantTokenizedMarketplace} from "../src/ERC3643CompliantTokenizedMarketplace.sol";
import {RealStateLib} from "../src/RealStateLib.sol";

contract Money is ERC20("money", "MNY") {
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract OrderBooksTest is Test {
    Money usd;
    address maker = address(0xA);
    address taker = address(0xB);

    function setUp() public {
        usd = new Money();
        usd.mint(taker, 1000);
    }

    function test_compliant_market_sell_order_can_be_filled() public {
        IdentityRegistry registry = new IdentityRegistry(address(this));
        registry.setVerified(maker, true);
        registry.setVerified(taker, true);
        ERC3643CompliantTokenizedMarketplace market =
            new ERC3643CompliantTokenizedMarketplace("uri", address(this), address(registry));
        market.mint(maker, 1, 10, "");

        uint256[] memory ids = new uint256[](1);
        ids[0] = 1;
        uint256[] memory five = new uint256[](1);
        five[0] = 5;

        vm.prank(maker);
        uint256 id =
            market.createOrder(address(0), ids, five, address(usd), RealStateLib.OrderType.SELL_ACTIVE, five, 0, 0);
        vm.startPrank(taker);
        usd.approve(address(market), type(uint256).max);
        market.fillOrder(id, five);
        vm.stopPrank();

        assertEq(market.balanceOf(taker, 1), 5);
        assertEq(usd.balanceOf(maker), 25);
    }

    function test_flat_discount_applies_once() public {
        ERC20Trade token = new ERC20Trade("t", "T", address(0xFEE));
        token.mint(maker, 10);
        vm.prank(maker);
        uint256 id = token.createOrder(address(0), 10, address(usd), ERC20Trade.OrderType.SELL_ACTIVE, 100, 100, 0);
        vm.startPrank(taker);
        usd.approve(address(token), type(uint256).max);
        token.fillOrder(id, 1); // discounted to zero
        token.fillOrder(id, 1); // full price
        vm.stopPrank();
        assertEq(usd.balanceOf(taker), 900);
    }

    function test_erc1155_mint_and_fill() public {
        ERC1155Trade token = new ERC1155Trade("uri", address(0xFEE));
        token.mint(maker, 1, 10);

        uint256[] memory ids = new uint256[](1);
        ids[0] = 1;
        uint256[] memory five = new uint256[](1);
        five[0] = 5;

        vm.prank(maker);
        uint256 id =
            token.createOrder(address(0), ids, five, address(usd), ERC1155Trade.OrderType.SELL_ACTIVE, five, 0, 0);
        vm.startPrank(taker);
        usd.approve(address(token), type(uint256).max);
        token.fillOrder(id, five);
        vm.stopPrank();
        assertEq(token.balanceOf(taker, 1), 5);
    }
}
