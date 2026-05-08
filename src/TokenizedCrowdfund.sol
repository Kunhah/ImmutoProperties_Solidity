// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { Ownable } from "@openzeppelin/contracts/access/Ownable.sol";
import { ReentrancyGuard } from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import { RealStateLib } from "./RealStateLib.sol";
import { IIdentityRegistry } from "./IIdentityRegistry.sol";

interface ICompliantToken {
    function identityRegistry() external view returns (IIdentityRegistry);
    function mint(address to, uint256 amount) external;
    function balanceOf(address owner) external view returns (uint256);
    function totalSupply() external view returns (uint256);
}

/*
Combined example: IdentityRegistry + ERC-3643-like compliant token + Crowdfunding contract.

What this file contains (MVP educational example):
- IdentityRegistry (AccessControl based) -- production registries should be off-chain KYC providers that set flags on-chain
- ERC3643CompliantToken -- ERC20 with MINTER_ROLE and KYC transfer checks (minimal ERC-3643 style)
- TokenizedCrowdfund -- crowdfunding contract that accepts stablecoin (e.g., USDC), records contributors (enumerable), holds funds,
  mints compliant tokens to contributors pro-rata once funded, and supports milestone voting/withdrawal.

Deployment notes:
1) Deploy IdentityRegistry and set KYC for accounts you want to allow.
2) Deploy ERC3643CompliantToken with registry address.
3) Deploy TokenizedCrowdfund with registry and stable token addresses.
4) Grant MINTER_ROLE on the token contract to the TokenizedCrowdfund contract so it can mint tokens when distributing.

WARNING: This is an illustrative example. Do not use in production without testing, audits, and legal review.
*/


// --------------------------- Crowdfunding Contract ---------------------------



contract TokenizedCrowdfund is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant WAD = 1e18;

    IIdentityRegistry public identityRegistry;
    IERC20 public stable; // e.g., USDC
    address public feeRecipient;
    uint256 public platformFeeBP = 100; // 1%
    uint256 public maxVotingBP = 2000; // 20% cap per wallet

    constructor(
        address _identityRegistry,
        address _stable,
        address _feeRecipient
    ) Ownable(msg.sender) {
        identityRegistry = IIdentityRegistry(_identityRegistry);
        stable = IERC20(_stable);
        feeRecipient = _feeRecipient;
    }

    // ---------------- trading/orderbook (adapted from your code) ----------------
    mapping(uint256 => address[]) public fractionalOwners;
    /// RealStateLib.Order[] public orders;

    function makePayment(
        uint256 id,
        uint256 amount,
        address tokenAddress,
        uint256 startIndex,
        uint256 endIndex
    ) external nonReentrant {
        if (fractionalOwners[id].length == 0) revert RealStateLib.PropertyDoesNotExist();
        IERC20 token = IERC20(tokenAddress);
        uint256 distance = fractionalOwners[id].length;
        require(distance >= endIndex, "Invalid start/end");

        for (uint256 i = startIndex; i <= endIndex; i++) {
            address owner = fractionalOwners[id][i];
            uint256 percentage = getOwnerPercentage(owner, id);
            // if token is compliant, ensure owner & payer verified
            if (isCompliant(tokenAddress)) {
                IIdentityRegistry reg = ICompliantToken(tokenAddress).identityRegistry();
                if (address(reg) != address(0)) {
                    require(reg.isVerified(owner), "Owner not KYC");
                    require(reg.isVerified(msg.sender), "Payer not KYC");
                }
            }
            token.safeTransferFrom(msg.sender, owner, (amount * percentage) / WAD);
        }
    }

    function isCompliant(address tokenAddress) internal view returns (bool) {
        try ICompliantToken(tokenAddress).identityRegistry() returns (IIdentityRegistry) {
            return true;
        } catch {
            return false;
        }
    }

    function getOwnerPercentage(address /*owner*/, uint256 id) public view returns (uint256) {
        // naive equal split for demo
        uint256 len = fractionalOwners[id].length;
        if (len == 0) return 0;
        return WAD / len;
    }

    // ---------------- Crowdfunding ----------------
    enum ProjectState { DRAFT, FUNDING, CANCELLED, FAILED, FUNDED, ACTIVE, COMPLETED }

    struct Milestone {
        string description;
        uint256 amount;
        bool approved;
        uint256 votesForBP; // basis points aggregated with caps
        uint256 votesAgainstBP;
    }

    struct Project {
        uint96 id;
        address planner;
        address tokenAddress; // compliant token
        uint256 goal;
        uint256 raised;
        ProjectState state;
        uint256 fundingDeadline;
        uint256 plannerStake;
        Milestone[] milestones;
        uint256 nextMilestoneIndex;
        uint256 totalTokens;
    }

    uint256 public projectCounter;
    mapping(uint256 => Project) public projects;
    mapping(uint256 => mapping(address => uint256)) public contributions;
    mapping(uint256 => address[]) public contributorList;
    mapping(uint256 => mapping(uint256 => mapping(address => bool))) public votedForMilestone;

    event ProjectCreated(uint256 indexed id, address planner, uint256 goal, uint256 deadline);
    event Funded(uint256 indexed projectId, address funder, uint256 amount);
    event GoalReached(uint256 indexed projectId);
    event ProjectCancelled(uint256 indexed projectId);
    event MilestoneProposed(uint256 indexed projectId, uint256 milestoneIdx, string desc, uint256 amount);
    event MilestoneApproved(uint256 indexed projectId, uint256 milestoneIdx);
    event PlannerWithdraw(uint256 indexed projectId, uint256 amount);
    event TokensDistributed(uint256 indexed projectId, uint256 totalTokens);

    // create project
    function createProject(
        uint256 goal,
        uint256 fundingDeadline,
        address tokenAddress,
        uint256 totalTokens,
        Milestone[] calldata _milestones,
        uint256 plannerStake
    ) external returns (uint256) {
        require(goal > 0, "Goal=0");
        require(fundingDeadline > block.timestamp, "Deadline in past");
        require(identityRegistry.isVerified(msg.sender), "Planner not KYC");

        uint256 pid = ++projectCounter;
        Project storage p = projects[pid];
        p.id = uint96(pid);
        p.planner = msg.sender;
        p.tokenAddress = tokenAddress;
        p.goal = goal;
        p.raised = 0;
        p.state = ProjectState.FUNDING;
        p.fundingDeadline = fundingDeadline;
        p.plannerStake = plannerStake;
        p.nextMilestoneIndex = 0;
        p.totalTokens = totalTokens;

        for (uint256 i = 0; i < _milestones.length; i++) {
            p.milestones.push(Milestone({
                description: _milestones[i].description,
                amount: _milestones[i].amount,
                approved: false,
                votesForBP: 0,
                votesAgainstBP: 0
            }));
            emit MilestoneProposed(pid, i, _milestones[i].description, _milestones[i].amount);
        }

        if (plannerStake > 0) {
            stable.safeTransferFrom(msg.sender, address(this), plannerStake);
        }

        emit ProjectCreated(pid, msg.sender, goal, fundingDeadline);
        return pid;
    }

    // fund project (enumerable)
    function fundProject(uint256 projectId, uint256 amount) external nonReentrant {
        Project storage p = projects[projectId];
        require(p.state == ProjectState.FUNDING, "Not funding");
        require(block.timestamp <= p.fundingDeadline, "Deadline passed");
        require(identityRegistry.isVerified(msg.sender), "Funder not KYC");
        require(amount > 0, "Zero amount");

        if (contributions[projectId][msg.sender] == 0) {
            contributorList[projectId].push(msg.sender);
        }

        stable.safeTransferFrom(msg.sender, address(this), amount);
        p.raised += amount;
        contributions[projectId][msg.sender] += amount;

        emit Funded(projectId, msg.sender, amount);

        if (p.raised >= p.goal) {
            p.state = ProjectState.FUNDED;
            emit GoalReached(projectId);
        }
    }

    // cancel by planner
    function cancelProject(uint256 projectId) external {
        Project storage p = projects[projectId];
        require(msg.sender == p.planner, "Only planner");
        require(p.state == ProjectState.FUNDING || p.state == ProjectState.DRAFT, "Cannot cancel");
        p.state = ProjectState.CANCELLED;
        emit ProjectCancelled(projectId);
    }

    // refund
    function refund(uint256 projectId) external nonReentrant {
        Project storage p = projects[projectId];
        require(p.state == ProjectState.CANCELLED || (p.state == ProjectState.FUNDING && block.timestamp > p.fundingDeadline && p.raised < p.goal), "Not refundable");
        uint256 contributed = contributions[projectId][msg.sender];
        require(contributed > 0, "No contribution");
        contributions[projectId][msg.sender] = 0;
        stable.safeTransfer(msg.sender, contributed);
    }

    // distribute tokens (enumerable approach) - requires token to grant MINTER_ROLE to this contract
    function distributeTokensEnumerable(uint256 projectId) external nonReentrant {
        Project storage p = projects[projectId];
        require(p.state == ProjectState.FUNDED, "Not funded");
        require(msg.sender == p.planner || msg.sender == owner(), "Not allowed");

        ICompliantToken token = ICompliantToken(p.tokenAddress);
        require(address(token.identityRegistry()) == address(identityRegistry), "Registry mismatch");

        uint256 platformFee = (p.raised * platformFeeBP) / 10000;
        if (platformFee > 0) {
            stable.safeTransfer(feeRecipient, platformFee);
        }

        address[] storage list = contributorList[projectId];
        uint256 totalTokens = p.totalTokens;
        for (uint256 i = 0; i < list.length; i++) {
            address investor = list[i];
            uint256 contrib = contributions[projectId][investor];
            if (contrib == 0) continue;
            uint256 amountToMint = (totalTokens * contrib) / p.raised;
            require(identityRegistry.isVerified(investor), "Investor not KYC");
            token.mint(investor, amountToMint);
        }

        p.state = ProjectState.ACTIVE;
        emit TokensDistributed(projectId, totalTokens);
    }

    // vote for milestone
    function voteMilestone(uint256 projectId, uint256 milestoneIdx, bool support) external {
        Project storage p = projects[projectId];
        require(p.state == ProjectState.ACTIVE, "Project not active");
        require(milestoneIdx < p.milestones.length, "Invalid milestone");
        require(!votedForMilestone[projectId][milestoneIdx][msg.sender], "Already voted");

        ICompliantToken token = ICompliantToken(p.tokenAddress);
        uint256 voterBalance = token.balanceOf(msg.sender);
        require(voterBalance > 0, "No tokens");

        uint256 totalSupply = token.totalSupply();
        uint256 rawBP = (voterBalance * 10000) / totalSupply; // basis points
        uint256 effectiveBP = rawBP;
        if (rawBP > maxVotingBP) effectiveBP = maxVotingBP;

        if (support) {
            p.milestones[milestoneIdx].votesForBP += effectiveBP;
        } else {
            p.milestones[milestoneIdx].votesAgainstBP += effectiveBP;
        }
        votedForMilestone[projectId][milestoneIdx][msg.sender] = true;

        uint256 forVotes = p.milestones[milestoneIdx].votesForBP;
        uint256 againstVotes = p.milestones[milestoneIdx].votesAgainstBP;

        // approve when > 50% and more for than against
        if (forVotes > 5000 && forVotes > againstVotes) {
            p.milestones[milestoneIdx].approved = true;
            emit MilestoneApproved(projectId, milestoneIdx);
        }
    }

    // planner withdraw
    function withdrawMilestone(uint256 projectId) external nonReentrant {
        Project storage p = projects[projectId];
        require(msg.sender == p.planner, "Only planner");
        uint256 idx = p.nextMilestoneIndex;
        require(idx < p.milestones.length, "No more milestones");
        Milestone storage m = p.milestones[idx];
        require(m.approved, "Milestone not approved");
        uint256 amount = m.amount;
        stable.safeTransfer(p.planner, amount);
        p.nextMilestoneIndex++;
        emit PlannerWithdraw(projectId, amount);
    }

    // admin setters
    function setPlatformFeeBP(uint256 bp) external onlyOwner {
        require(bp <= 2000, "Fee too high");
        platformFeeBP = bp;
    }

    function setMaxVotingBP(uint256 bp) external onlyOwner {
        require(bp >= 100 && bp <= 10000, "Invalid bp");
        maxVotingBP = bp;
    }

    function setIdentityRegistry(address reg) external onlyOwner {
        identityRegistry = IIdentityRegistry(reg);
    }
}
