// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {TokenizedCrowdfund} from "../src/TokenizedCrowdfund.sol";
import {IdentityRegistry} from "../src/IdentityRegistry.sol";
import {IIdentityRegistry} from "../src/IIdentityRegistry.sol";

contract Coin is ERC20("coin", "COIN") {
    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract Share is Coin {
    IIdentityRegistry public identityRegistry;

    constructor(address registry) {
        identityRegistry = IIdentityRegistry(registry);
    }
}

contract TokenizedCrowdfundTest is Test {
    IdentityRegistry registry;
    Coin usd;
    Share share;
    TokenizedCrowdfund fund;

    address a = address(0xA);
    address b = address(0xB);
    address c = address(0xC);
    address planner = address(0xD);
    address feeTo = address(0xFEE);

    function setUp() public {
        registry = new IdentityRegistry(address(this));
        usd = new Coin();
        share = new Share(address(registry));
        fund = new TokenizedCrowdfund(address(registry), address(usd), feeTo);
        address[4] memory users = [a, b, c, planner];
        for (uint256 i; i < users.length; i++) {
            registry.setVerified(users[i], true);
            usd.mint(users[i], 1000);
            vm.prank(users[i]);
            usd.approve(address(fund), type(uint256).max);
        }
    }

    function _milestones(uint256 amount) internal pure returns (TokenizedCrowdfund.Milestone[] memory m) {
        m = new TokenizedCrowdfund.Milestone[](1);
        m[0].amount = amount;
    }

    /// goal 300, 1% fee, one milestone of 297
    function _create(uint256 stake) internal returns (uint256 id) {
        vm.prank(planner);
        id = fund.createProject(300, block.timestamp + 1 days, address(share), 300, _milestones(297), stake);
    }

    function _fundAll(uint256 id) internal {
        address[3] memory users = [a, b, c];
        for (uint256 i; i < users.length; i++) {
            vm.prank(users[i]);
            fund.fundProject(id, 100);
        }
        fund.activateProject(id);
    }

    function _approve(uint256 id) internal {
        vm.prank(a);
        fund.voteMilestone(id, 0, true);
        vm.prank(b);
        fund.voteMilestone(id, 0, true);
        vm.prank(c);
        fund.voteMilestone(id, 0, true);
    }

    function test_milestones_cannot_exceed_goal_minus_fee() public {
        vm.prank(planner);
        vm.expectRevert(bytes("Milestones != goal - fee"));
        fund.createProject(300, block.timestamp + 1 days, address(share), 300, _milestones(596), 0);
    }

    function test_withdraw_only_spends_own_project() public {
        uint256 other = _create(0);
        vm.prank(a);
        fund.fundProject(other, 299);

        uint256 id = _create(0);
        vm.prank(a);
        fund.fundProject(id, 100);
        vm.prank(b);
        fund.fundProject(id, 100);
        vm.prank(c);
        fund.fundProject(id, 100);
        fund.activateProject(id);
        // only 3 verified wallets capped at 20% each: 60% approves
        _approve(id);
        vm.prank(planner);
        fund.withdrawMilestone(id);

        assertEq(fund.escrow(id), 0);
        assertEq(fund.escrow(other), 299);
        assertEq(usd.balanceOf(address(fund)), 299);
        assertEq(usd.balanceOf(feeTo), 3);
    }

    function test_cannot_overfund() public {
        uint256 id = _create(0);
        vm.prank(a);
        vm.expectRevert(bytes("Exceeds goal"));
        fund.fundProject(id, 301);
    }

    function test_moving_tokens_does_not_add_votes() public {
        uint256 id = _create(0);
        _fundAll(id);
        vm.startPrank(a);
        fund.claimTokens(id);
        fund.voteMilestone(id, 0, true);
        share.transfer(address(0x5), 100);
        vm.stopPrank();

        registry.setVerified(address(0x5), true);
        vm.prank(address(0x5));
        vm.expectRevert(bytes("No contribution"));
        fund.voteMilestone(id, 0, true);
    }

    function test_unverified_investor_does_not_block_claims() public {
        uint256 id = _create(0);
        _fundAll(id);
        registry.setVerified(a, false);

        vm.prank(a);
        vm.expectRevert(bytes("Investor not KYC"));
        fund.claimTokens(id);

        vm.startPrank(b);
        fund.claimTokens(id);
        assertEq(share.balanceOf(b), 100);
        vm.expectRevert(bytes("Already claimed"));
        fund.claimTokens(id);
        vm.stopPrank();
    }

    function test_refund_after_missed_goal_returns_contribution_and_stake() public {
        uint256 id = _create(50);
        vm.prank(a);
        fund.fundProject(id, 100);
        vm.warp(block.timestamp + 2 days);

        vm.prank(a);
        fund.refund(id);
        vm.prank(planner);
        fund.reclaimStake(id);

        assertEq(usd.balanceOf(a), 1000);
        assertEq(usd.balanceOf(planner), 1000);
        assertEq(usd.balanceOf(address(fund)), 0);
    }

    function test_stake_locked_while_active_and_returned_on_completion() public {
        uint256 id = _create(50);
        _fundAll(id);
        vm.prank(planner);
        vm.expectRevert(bytes("Stake locked"));
        fund.reclaimStake(id);

        _approve(id);
        vm.startPrank(planner);
        fund.withdrawMilestone(id);
        fund.reclaimStake(id);
        vm.stopPrank();
        assertEq(usd.balanceOf(address(fund)), 0);
    }
}
