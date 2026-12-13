// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IdentityRegistry} from "../src/IdentityRegistry.sol";
import {ERC3643CompliantTokenizedMarketplace} from "../src/ERC3643CompliantTokenizedMarketplace.sol";

contract IdentityComplianceTest is Test {
    IdentityRegistry registry;
    ERC3643CompliantTokenizedMarketplace market;

    address admin = address(0xA11CE);
    address alice = address(0xA);
    address bob = address(0xB);

    function setUp() public {
        registry = new IdentityRegistry(admin);
        market = new ERC3643CompliantTokenizedMarketplace("https://example/{id}", admin, address(registry));
    }

    function test_admin_can_verify() public {
        vm.prank(admin);
        registry.setVerified(alice, true);
        assertTrue(registry.isVerified(alice));
    }

    function test_mint_requires_verified_recipient() public {
        vm.prank(admin);
        vm.expectRevert(bytes("recipient not verified"));
        market.mint(alice, 1, 100, "");
    }

    function test_mint_succeeds_when_verified() public {
        vm.prank(admin);
        registry.setVerified(alice, true);
        vm.prank(admin);
        market.mint(alice, 1, 100, "");
        assertEq(market.balanceOf(alice, 1), 100);
    }

    function test_transfer_blocked_when_recipient_not_verified() public {
        vm.prank(admin);
        registry.setVerified(alice, true);
        vm.prank(admin);
        market.mint(alice, 1, 100, "");

        vm.prank(alice);
        vm.expectRevert(bytes("ERC3643: recipient not verified"));
        market.safeTransferFrom(alice, bob, 1, 50, "");
    }

    function test_transfer_works_between_verified() public {
        vm.prank(admin);
        registry.setVerified(alice, true);
        vm.prank(admin);
        registry.setVerified(bob, true);
        vm.prank(admin);
        market.mint(alice, 1, 100, "");

        vm.prank(alice);
        market.safeTransferFrom(alice, bob, 1, 40, "");
        assertEq(market.balanceOf(alice, 1), 60);
        assertEq(market.balanceOf(bob, 1), 40);
    }
}
