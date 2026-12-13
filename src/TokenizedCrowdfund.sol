// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IIdentityRegistry} from "./IIdentityRegistry.sol";

interface ICompliantToken {
    function identityRegistry() external view returns (IIdentityRegistry);
    function mint(address to, uint256 amount) external;
}

/**
 * @title TokenizedCrowdfund
 * @notice Stablecoin crowdfunding with KYC checks, token claims and milestone-based release of funds.
 * @dev Each project's money is accounted separately in `escrow`, so one project can never spend another's.
 *      Voting weight comes from contributions, which cannot change after funding, so it cannot be moved
 *      between wallets. Trust assumptions: `stable` is a standard ERC-20 (no transfer fees or rebasing),
 *      and funders check the project's token before funding. The token must let this contract mint.
 *      Funds stay in escrow if funders never approve a milestone.
 */
contract TokenizedCrowdfund is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant WAD = 1e18;

    IIdentityRegistry public identityRegistry;
    IERC20 public stable; // e.g., USDC
    address public feeRecipient;
    uint256 public platformFeeBP = 100; // 1%
    uint256 public maxVotingBP = 2000; // 20% cap per wallet

    constructor(address _identityRegistry, address _stable, address _feeRecipient) Ownable(msg.sender) {
        identityRegistry = IIdentityRegistry(_identityRegistry);
        stable = IERC20(_stable);
        feeRecipient = _feeRecipient;
    }

    // ---------------- Crowdfunding ----------------
    enum ProjectState {
        NONE,
        FUNDING,
        CANCELLED,
        FUNDED,
        ACTIVE,
        COMPLETED
    }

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
    /// @notice Stablecoin still held for each project (contributions not yet paid out).
    mapping(uint256 => uint256) public escrow;
    /// @notice Platform fee fixed when the project was created.
    mapping(uint256 => uint256) public projectFeeBP;
    mapping(uint256 => mapping(address => bool)) public tokensClaimed;
    mapping(uint256 => mapping(uint256 => mapping(address => bool))) public votedForMilestone;

    event ProjectCreated(uint256 indexed id, address planner, uint256 goal, uint256 deadline);
    event Funded(uint256 indexed projectId, address funder, uint256 amount);
    event GoalReached(uint256 indexed projectId);
    event ProjectCancelled(uint256 indexed projectId);
    event MilestoneProposed(uint256 indexed projectId, uint256 milestoneIdx, string desc, uint256 amount);
    event MilestoneApproved(uint256 indexed projectId, uint256 milestoneIdx);
    event PlannerWithdraw(uint256 indexed projectId, uint256 amount);
    event ProjectActivated(uint256 indexed projectId, uint256 fee);
    event TokensClaimed(uint256 indexed projectId, address indexed investor, uint256 amount);
    event StakeReturned(uint256 indexed projectId, uint256 amount);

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

        // Milestones must add up to exactly what the planner can receive: goal minus fee.
        uint256 milestoneTotal;
        for (uint256 i = 0; i < _milestones.length; i++) {
            require(_milestones[i].amount > 0, "Zero milestone");
            milestoneTotal += _milestones[i].amount;
        }
        require(milestoneTotal == goal - (goal * platformFeeBP) / 10000, "Milestones != goal - fee");

        uint256 pid = ++projectCounter;
        Project storage p = projects[pid];
        projectFeeBP[pid] = platformFeeBP;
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
            p.milestones
                .push(
                    Milestone({
                        description: _milestones[i].description,
                        amount: _milestones[i].amount,
                        approved: false,
                        votesForBP: 0,
                        votesAgainstBP: 0
                    })
                );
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
        require(amount <= p.goal - p.raised, "Exceeds goal");

        stable.safeTransferFrom(msg.sender, address(this), amount);
        p.raised += amount;
        contributions[projectId][msg.sender] += amount;
        escrow[projectId] += amount;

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
        require(p.state == ProjectState.FUNDING, "Cannot cancel");
        p.state = ProjectState.CANCELLED;
        emit ProjectCancelled(projectId);
    }

    // refund
    function refund(uint256 projectId) external nonReentrant {
        Project storage p = projects[projectId];
        require(
            p.state == ProjectState.CANCELLED
                || (p.state == ProjectState.FUNDING && block.timestamp > p.fundingDeadline && p.raised < p.goal),
            "Not refundable"
        );
        uint256 contributed = contributions[projectId][msg.sender];
        require(contributed > 0, "No contribution");
        contributions[projectId][msg.sender] = 0;
        escrow[projectId] -= contributed;
        stable.safeTransfer(msg.sender, contributed);
    }

    // Takes the platform fee and opens the project. Anyone may call it once the goal is met.
    function activateProject(uint256 projectId) external nonReentrant {
        Project storage p = projects[projectId];
        require(p.state == ProjectState.FUNDED, "Not funded");
        require(
            address(ICompliantToken(p.tokenAddress).identityRegistry()) == address(identityRegistry),
            "Registry mismatch"
        );

        uint256 fee = (p.raised * projectFeeBP[projectId]) / 10000;
        p.state = ProjectState.ACTIVE;
        escrow[projectId] -= fee;
        if (fee > 0) {
            stable.safeTransfer(feeRecipient, fee);
        }
        emit ProjectActivated(projectId, fee);
    }

    // Each investor mints their own share, so one unverified investor cannot block the others.
    function claimTokens(uint256 projectId) external nonReentrant {
        Project storage p = projects[projectId];
        require(p.state == ProjectState.ACTIVE || p.state == ProjectState.COMPLETED, "Not active");
        require(identityRegistry.isVerified(msg.sender), "Investor not KYC");
        require(!tokensClaimed[projectId][msg.sender], "Already claimed");
        uint256 contributed = contributions[projectId][msg.sender];
        require(contributed > 0, "No contribution");

        uint256 amount = (p.totalTokens * contributed) / p.raised;
        tokensClaimed[projectId][msg.sender] = true;
        ICompliantToken(p.tokenAddress).mint(msg.sender, amount);
        emit TokensClaimed(projectId, msg.sender, amount);
    }

    // Returns the planner's stake once the project is cancelled, has failed or is complete.
    function reclaimStake(uint256 projectId) external nonReentrant {
        Project storage p = projects[projectId];
        require(msg.sender == p.planner, "Only planner");
        bool failed = p.state == ProjectState.FUNDING && block.timestamp > p.fundingDeadline;
        require(p.state == ProjectState.CANCELLED || p.state == ProjectState.COMPLETED || failed, "Stake locked");
        uint256 stake = p.plannerStake;
        require(stake > 0, "No stake");
        p.plannerStake = 0;
        stable.safeTransfer(msg.sender, stake);
        emit StakeReturned(projectId, stake);
    }

    // vote for milestone
    function voteMilestone(uint256 projectId, uint256 milestoneIdx, bool support) external {
        Project storage p = projects[projectId];
        require(p.state == ProjectState.ACTIVE, "Project not active");
        require(milestoneIdx < p.milestones.length, "Invalid milestone");
        require(!votedForMilestone[projectId][milestoneIdx][msg.sender], "Already voted");

        require(identityRegistry.isVerified(msg.sender), "Voter not KYC");
        uint256 contributed = contributions[projectId][msg.sender];
        require(contributed > 0, "No contribution");

        uint256 rawBP = (contributed * 10000) / p.raised; // basis points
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
        p.nextMilestoneIndex++;
        escrow[projectId] -= amount; // reverts if this project does not hold enough
        if (p.nextMilestoneIndex == p.milestones.length) p.state = ProjectState.COMPLETED;
        stable.safeTransfer(p.planner, amount);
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
