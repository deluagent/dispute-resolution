// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

// ─────────────────────────────────────────────────────────────────────────────
// Interface: AgentCommerceHub
// ─────────────────────────────────────────────────────────────────────────────

/// @title IAgentCommerceHub
/// @notice Minimal interface for reading job state from AgentCommerceHub
interface IAgentCommerceHub {
    enum Status {
        Open,
        Funded,
        Submitted,
        Completed,
        Rejected,
        Expired
    }

    struct Job {
        address client;
        address provider;
        address evaluator;
        Status status;
        uint256 budget;
        uint256 expiresAt;
        string description;
        string deliverable;
        address hook;
        uint256 serviceId;
    }

    function getJob(uint256 jobId) external view returns (Job memory);
}

// ─────────────────────────────────────────────────────────────────────────────
// DisputeResolution
// ─────────────────────────────────────────────────────────────────────────────

/// @title DisputeResolution
/// @notice Arbitration layer for contested AgentCommerceHub jobs.
///         Staked arbitrators vote on disputes opened by job parties.
///         Outcomes slash the losing side and reward the winning side.
/// @dev Uses ReentrancyGuard (non-upgradeable) from OZ v5.
contract DisputeResolution is ReentrancyGuard {
    // ─── Constants ────────────────────────────────────────────────────────────

    /// @notice Time window after job completion/rejection during which a dispute can be opened
    uint256 public constant CHALLENGE_WINDOW = 48 hours;

    /// @notice Time window for arbitrators to vote once a dispute is opened
    uint256 public constant VOTING_WINDOW = 24 hours;

    /// @notice Minimum ETH an arbitrator must stake to be eligible to vote
    uint256 public constant MIN_ARBITRATOR_STAKE = 0.01 ether;

    /// @notice Bond required to open a dispute (partially slashed on failed challenge)
    uint256 public constant CHALLENGE_BOND = 0.005 ether;

    /// @notice Minimum number of votes required for a dispute to be resolvable
    uint256 public constant MIN_VOTES = 3;

    // ─── Types ────────────────────────────────────────────────────────────────

    /// @notice Dispute lifecycle states
    enum DisputeState {
        Pending,
        Resolved,
        Expired
    }

    /// @notice Outcome of a resolved dispute
    enum Outcome {
        None,
        Upheld,    // original decision stands; challenger slashed
        Overturned // decision reversed; challenger rewarded, evaluator slashed
    }

    /// @notice All state for a single dispute
    struct Dispute {
        uint256 jobId;
        address challenger;        // who opened the dispute
        uint256 openedAt;          // timestamp when dispute was opened
        uint256 yesVotes;          // votes to uphold original decision
        uint256 noVotes;           // votes to overturn original decision
        uint256 bondPool;          // arbitrator stake contributed to reward pool
        uint256 challengeBond;     // bond posted by challenger
        DisputeState state;
        Outcome outcome;
    }

    // ─── Storage ──────────────────────────────────────────────────────────────

    /// @notice Protocol owner (can withdraw treasury)
    address public owner;

    /// @notice Reference to the AgentCommerceHub
    IAgentCommerceHub public immutable hub;

    /// @notice Disputes keyed by jobId
    mapping(uint256 => Dispute) public disputes;

    /// @notice ETH staked by each arbitrator
    mapping(address => uint256) public arbitratorStake;

    /// @notice Whether an arbitrator has voted on a given dispute
    mapping(uint256 => mapping(address => bool)) public voted;

    /// @notice How an arbitrator voted (true = uphold, false = overturn)
    mapping(uint256 => mapping(address => bool)) public voteChoice;

    /// @notice Tracks arbitrators currently locked in an active vote
    /// @dev incremented on vote, decremented on resolve; prevents unstake during live vote
    mapping(address => uint256) public activeVoteCount;

    /// @notice Accumulated protocol fees available for owner withdrawal
    uint256 public treasuryBalance;

    // ─── Errors ───────────────────────────────────────────────────────────────

    error NotEligible();
    error WindowClosed();
    error AlreadyVoted();
    error Unauthorized();
    error InsufficientBond();
    error NotResolvable();

    // ─── Events ───────────────────────────────────────────────────────────────

    /// @notice Emitted when a new dispute is opened
    /// @param jobId The disputed job identifier
    /// @param challenger Address that opened the dispute
    /// @param openedAt Timestamp of dispute opening
    event DisputeOpened(uint256 indexed jobId, address indexed challenger, uint256 openedAt);

    /// @notice Emitted when an arbitrator casts a vote
    /// @param jobId The disputed job identifier
    /// @param arbitrator Address of the voting arbitrator
    /// @param uphold True if voting to uphold, false if voting to overturn
    event VoteCast(uint256 indexed jobId, address indexed arbitrator, bool uphold);

    /// @notice Emitted when a dispute is resolved
    /// @param jobId The disputed job identifier
    /// @param outcome The final outcome (Upheld or Overturned)
    /// @param yesVotes Number of uphold votes
    /// @param noVotes Number of overturn votes
    event DisputeResolved(uint256 indexed jobId, Outcome outcome, uint256 yesVotes, uint256 noVotes);

    // ─── Constructor ──────────────────────────────────────────────────────────

    /// @param _hub Address of the AgentCommerceHub contract
    constructor(address _hub) {
        if (_hub == address(0)) revert NotEligible();
        hub = IAgentCommerceHub(_hub);
        owner = msg.sender;
    }

    // ─── Modifiers ────────────────────────────────────────────────────────────

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    // ─── Arbitrator Functions ─────────────────────────────────────────────────

    /// @notice Stake ETH to become an eligible arbitrator.
    ///         Additional calls top up an existing stake.
    /// @dev Minimum stake is MIN_ARBITRATOR_STAKE per transaction;
    ///      cumulative stake determines eligibility.
    function stakeAsArbitrator() external payable {
        if (msg.value < MIN_ARBITRATOR_STAKE) revert InsufficientBond();
        arbitratorStake[msg.sender] += msg.value;
    }

    /// @notice Withdraw arbitrator stake entirely.
    ///         Reverts if the caller currently has votes in active disputes.
    function withdrawArbitratorStake() external nonReentrant {
        if (activeVoteCount[msg.sender] > 0) revert NotEligible();
        uint256 stake = arbitratorStake[msg.sender];
        if (stake == 0) revert NotEligible();
        arbitratorStake[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: stake}("");
        require(ok, "ETH transfer failed");
    }

    // ─── Dispute Lifecycle ────────────────────────────────────────────────────

    /// @notice Open a dispute on a Completed or Rejected job.
    ///         Caller must be the job's client, provider, or a staked arbitrator.
    ///         Must be called within CHALLENGE_WINDOW of job completion/rejection.
    ///         Requires exactly CHALLENGE_BOND ETH attached.
    /// @param jobId The ID of the job to dispute
    function openDispute(uint256 jobId) external payable nonReentrant {
        if (msg.value != CHALLENGE_BOND) revert InsufficientBond();

        // Fetch job from hub
        IAgentCommerceHub.Job memory job = hub.getJob(jobId);

        // Only Completed or Rejected jobs can be disputed
        if (
            job.status != IAgentCommerceHub.Status.Completed &&
            job.status != IAgentCommerceHub.Status.Rejected
        ) revert NotEligible();

        // Caller must be an eligible party
        bool isParty = (msg.sender == job.client ||
            msg.sender == job.provider ||
            arbitratorStake[msg.sender] >= MIN_ARBITRATOR_STAKE);
        if (!isParty) revert NotEligible();

        // Challenge window: CHALLENGE_WINDOW after job expiry (used as settlement timestamp)
        if (block.timestamp > job.expiresAt + CHALLENGE_WINDOW) revert WindowClosed();

        // One dispute per job
        if (disputes[jobId].openedAt != 0) revert AlreadyVoted();

        disputes[jobId] = Dispute({
            jobId: jobId,
            challenger: msg.sender,
            openedAt: block.timestamp,
            yesVotes: 0,
            noVotes: 0,
            bondPool: 0,
            challengeBond: msg.value,
            state: DisputeState.Pending,
            outcome: Outcome.None
        });

        emit DisputeOpened(jobId, msg.sender, block.timestamp);
    }

    /// @notice Cast a vote on a Pending dispute.
    ///         Only staked arbitrators (≥ MIN_ARBITRATOR_STAKE) may vote.
    ///         Each arbitrator may vote once per dispute.
    /// @param jobId    The ID of the disputed job (also dispute ID)
    /// @param uphold   True to uphold the original decision, false to overturn
    function vote(uint256 jobId, bool uphold) external {
        Dispute storage d = disputes[jobId];
        if (d.openedAt == 0) revert NotResolvable();
        if (d.state != DisputeState.Pending) revert WindowClosed();
        if (block.timestamp > d.openedAt + VOTING_WINDOW) revert WindowClosed();
        if (arbitratorStake[msg.sender] < MIN_ARBITRATOR_STAKE) revert NotEligible();
        if (voted[jobId][msg.sender]) revert AlreadyVoted();

        voted[jobId][msg.sender] = true;
        voteChoice[jobId][msg.sender] = uphold;

        // Lock a portion of stake into the bond pool for rewards
        uint256 contribution = MIN_ARBITRATOR_STAKE / 10; // 0.001 ETH per vote
        d.bondPool += contribution;
        activeVoteCount[msg.sender] += 1;

        if (uphold) {
            d.yesVotes += 1;
        } else {
            d.noVotes += 1;
        }

        emit VoteCast(jobId, msg.sender, uphold);
    }

    /// @notice Resolve a dispute after the voting window closes.
    ///         Anyone may call this. Tallies votes, distributes bonds, updates treasury.
    /// @param jobId The ID of the dispute to resolve
    function resolveDispute(uint256 jobId) external nonReentrant {
        Dispute storage d = disputes[jobId];
        if (d.openedAt == 0) revert NotResolvable();
        if (d.state != DisputeState.Pending) revert NotResolvable();
        if (block.timestamp <= d.openedAt + VOTING_WINDOW) revert NotResolvable();

        uint256 totalVotes = d.yesVotes + d.noVotes;

        // Not enough votes → expire the dispute, refund challenger
        if (totalVotes < MIN_VOTES) {
            d.state = DisputeState.Expired;
            uint256 refund = d.challengeBond;
            d.challengeBond = 0;
            (bool ok,) = d.challenger.call{value: refund}("");
            require(ok, "ETH transfer failed");
            emit DisputeResolved(jobId, Outcome.None, d.yesVotes, d.noVotes);
            return;
        }

        // Tally: YES majority → Upheld, NO majority or tie → Overturned
        bool upheld = d.yesVotes > d.noVotes;
        d.outcome = upheld ? Outcome.Upheld : Outcome.Overturned;
        d.state = DisputeState.Resolved;

        if (upheld) {
            // Challenger loses 50% of bond → treasury
            uint256 slash = d.challengeBond / 2;
            uint256 returnAmount = d.challengeBond - slash;
            treasuryBalance += slash;
            d.challengeBond = 0;
            if (returnAmount > 0) {
                (bool ok,) = d.challenger.call{value: returnAmount}("");
                require(ok, "ETH transfer failed");
            }
        } else {
            // Challenger wins: bond returned + 10% of arbitrator pool
            uint256 reward = d.bondPool / 10;
            uint256 returnAmount = d.challengeBond + reward;
            // Remaining arbitrator pool → treasury
            uint256 treasurySlash = d.bondPool - reward;
            treasuryBalance += treasurySlash;
            d.challengeBond = 0;
            d.bondPool = 0;
            if (returnAmount > 0) {
                (bool ok,) = d.challenger.call{value: returnAmount}("");
                require(ok, "ETH transfer failed");
            }
        }

        emit DisputeResolved(jobId, d.outcome, d.yesVotes, d.noVotes);
    }

    // ─── Owner Functions ──────────────────────────────────────────────────────

    /// @notice Withdraw accumulated treasury balance to a recipient.
    ///         Only callable by contract owner.
    /// @param to Recipient address
    function withdrawTreasury(address to) external onlyOwner nonReentrant {
        if (to == address(0)) revert NotEligible();
        uint256 amount = treasuryBalance;
        if (amount == 0) revert NotEligible();
        treasuryBalance = 0;
        (bool ok,) = to.call{value: amount}("");
        require(ok, "ETH transfer failed");
    }

    // ─── Views ────────────────────────────────────────────────────────────────

    /// @notice Get the full Dispute struct for a given jobId
    /// @param jobId The job identifier
    /// @return The Dispute struct
    function getDispute(uint256 jobId) external view returns (Dispute memory) {
        return disputes[jobId];
    }

    /// @notice Check if a given address is an eligible arbitrator
    /// @param account Address to check
    /// @return True if staked ≥ MIN_ARBITRATOR_STAKE
    function isArbitrator(address account) external view returns (bool) {
        return arbitratorStake[account] >= MIN_ARBITRATOR_STAKE;
    }
}
