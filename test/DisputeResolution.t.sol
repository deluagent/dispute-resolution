// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "../src/DisputeResolution.sol";

// ─────────────────────────────────────────────────────────────────────────────
// Mock AgentCommerceHub
// ─────────────────────────────────────────────────────────────────────────────

contract MockHub {
    mapping(uint256 => IAgentCommerceHub.Job) private _jobs;

    function setJob(uint256 jobId, IAgentCommerceHub.Job memory job) external {
        _jobs[jobId] = job;
    }

    function getJob(uint256 jobId) external view returns (IAgentCommerceHub.Job memory) {
        return _jobs[jobId];
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// DisputeResolutionTest
// ─────────────────────────────────────────────────────────────────────────────

contract DisputeResolutionTest is Test {
    DisputeResolution internal dr;
    MockHub internal hub;

    address internal owner   = address(0xA11CE);
    address internal client  = address(0xC1);
    address internal provider = address(0xC2);
    address internal evaluator = address(0xC3);
    address internal arb1    = address(0xAB1);
    address internal arb2    = address(0xAB2);
    address internal arb3    = address(0xAB3);
    address internal arb4    = address(0xAB4);
    address internal stranger = address(0xDEAD);

    uint256 internal constant JOB_ID = 1;

    // ─── Setup ────────────────────────────────────────────────────────────────

    function setUp() public {
        vm.deal(owner,    10 ether);
        vm.deal(client,   10 ether);
        vm.deal(provider, 10 ether);
        vm.deal(arb1,     10 ether);
        vm.deal(arb2,     10 ether);
        vm.deal(arb3,     10 ether);
        vm.deal(arb4,     10 ether);
        vm.deal(stranger, 10 ether);

        hub = new MockHub();

        vm.prank(owner);
        dr = new DisputeResolution(address(hub));

        // Seed a default completed job (expiresAt = now + 1 day so challenge window is open)
        _setJob(JOB_ID, IAgentCommerceHub.Status.Completed, block.timestamp + 1 days);
    }

    // ─── Helpers ──────────────────────────────────────────────────────────────

    function _setJob(uint256 jobId, IAgentCommerceHub.Status status, uint256 expiresAt) internal {
        hub.setJob(jobId, IAgentCommerceHub.Job({
            client:      client,
            provider:    provider,
            evaluator:   evaluator,
            status:      status,
            budget:      1 ether,
            expiresAt:   expiresAt,
            description: "test job",
            deliverable: "deliverable",
            hook:        address(0),
            serviceId:   0
        }));
    }

    /// Stake ETH as each arbitrator
    function _stakeArbitrators() internal {
        vm.prank(arb1); dr.stakeAsArbitrator{value: 0.01 ether}();
        vm.prank(arb2); dr.stakeAsArbitrator{value: 0.01 ether}();
        vm.prank(arb3); dr.stakeAsArbitrator{value: 0.01 ether}();
        vm.prank(arb4); dr.stakeAsArbitrator{value: 0.01 ether}();
    }

    /// Open a dispute as client
    function _openDispute() internal {
        vm.prank(client);
        dr.openDispute{value: 0.005 ether}(JOB_ID);
    }

    /// Vote with 3 arbitrators (all uphold by default)
    function _voteAll(bool uphold) internal {
        vm.prank(arb1); dr.vote(JOB_ID, uphold);
        vm.prank(arb2); dr.vote(JOB_ID, uphold);
        vm.prank(arb3); dr.vote(JOB_ID, uphold);
    }

    // ─── Test 1: Arbitrator stake ─────────────────────────────────────────────

    function test_StakeAsArbitrator() public {
        vm.prank(arb1);
        dr.stakeAsArbitrator{value: 0.01 ether}();
        assertEq(dr.arbitratorStake(arb1), 0.01 ether);
        assertTrue(dr.isArbitrator(arb1));
    }

    // ─── Test 2: Stake below minimum reverts ──────────────────────────────────

    function test_StakeBelowMinimumReverts() public {
        vm.prank(arb1);
        vm.expectRevert(DisputeResolution.InsufficientBond.selector);
        dr.stakeAsArbitrator{value: 0.009 ether}();
    }

    // ─── Test 3: Arbitrator unstake ───────────────────────────────────────────

    function test_WithdrawArbitratorStake() public {
        vm.prank(arb1);
        dr.stakeAsArbitrator{value: 0.01 ether}();

        uint256 before = arb1.balance;
        vm.prank(arb1);
        dr.withdrawArbitratorStake();

        assertEq(dr.arbitratorStake(arb1), 0);
        assertEq(arb1.balance, before + 0.01 ether);
    }

    // ─── Test 4: Cannot unstake while active vote ─────────────────────────────

    function test_CannotUnstakeWhileActiveVote() public {
        _stakeArbitrators();
        _openDispute();

        vm.prank(arb1);
        dr.vote(JOB_ID, true);

        vm.prank(arb1);
        vm.expectRevert(DisputeResolution.NotEligible.selector);
        dr.withdrawArbitratorStake();
    }

    // ─── Test 5: Open dispute within window ───────────────────────────────────

    function test_OpenDisputeWithinWindow() public {
        vm.prank(client);
        dr.openDispute{value: 0.005 ether}(JOB_ID);

        DisputeResolution.Dispute memory d = dr.getDispute(JOB_ID);
        assertEq(d.challenger, client);
        assertEq(d.challengeBond, 0.005 ether);
        assertEq(uint256(d.state), uint256(DisputeResolution.DisputeState.Pending));
    }

    // ─── Test 6: Open dispute outside window reverts ──────────────────────────

    function test_OpenDisputeOutsideWindowReverts() public {
        // expiresAt = block.timestamp + 1 day; CHALLENGE_WINDOW = 48h
        // Jump past expiresAt + 48h
        vm.warp(block.timestamp + 1 days + 48 hours + 1);

        vm.prank(client);
        vm.expectRevert(DisputeResolution.WindowClosed.selector);
        dr.openDispute{value: 0.005 ether}(JOB_ID);
    }

    // ─── Test 7: Open dispute on non-eligible job status reverts ─────────────

    function test_OpenDisputeWrongStatusReverts() public {
        _setJob(JOB_ID, IAgentCommerceHub.Status.Open, block.timestamp + 1 days);

        vm.prank(client);
        vm.expectRevert(DisputeResolution.NotEligible.selector);
        dr.openDispute{value: 0.005 ether}(JOB_ID);
    }

    // ─── Test 8: Vote cast by arbitrator ─────────────────────────────────────

    function test_VoteCast() public {
        _stakeArbitrators();
        _openDispute();

        vm.prank(arb1);
        dr.vote(JOB_ID, true);

        DisputeResolution.Dispute memory d = dr.getDispute(JOB_ID);
        assertEq(d.yesVotes, 1);
        assertTrue(dr.voted(JOB_ID, arb1));
    }

    // ─── Test 9: Double-vote reverts ─────────────────────────────────────────

    function test_DoubleVoteReverts() public {
        _stakeArbitrators();
        _openDispute();

        vm.prank(arb1);
        dr.vote(JOB_ID, true);

        vm.prank(arb1);
        vm.expectRevert(DisputeResolution.AlreadyVoted.selector);
        dr.vote(JOB_ID, true);
    }

    // ─── Test 10: Non-arbitrator vote reverts ────────────────────────────────

    function test_NonArbitratorVoteReverts() public {
        _openDispute();

        vm.prank(stranger);
        vm.expectRevert(DisputeResolution.NotEligible.selector);
        dr.vote(JOB_ID, true);
    }

    // ─── Test 11: Resolve dispute — uphold outcome ───────────────────────────

    function test_ResolveDisputeUphold() public {
        _stakeArbitrators();
        _openDispute();
        _voteAll(true); // 3 YES votes

        vm.warp(block.timestamp + 25 hours); // past voting window

        uint256 treasuryBefore = dr.treasuryBalance();
        uint256 challengerBefore = client.balance;

        dr.resolveDispute(JOB_ID);

        DisputeResolution.Dispute memory d = dr.getDispute(JOB_ID);
        assertEq(uint256(d.outcome), uint256(DisputeResolution.Outcome.Upheld));
        assertEq(uint256(d.state), uint256(DisputeResolution.DisputeState.Resolved));

        // Challenger loses 50% of bond (0.0025 ETH) → treasury
        assertEq(dr.treasuryBalance(), treasuryBefore + 0.0025 ether);
        // Challenger gets remaining 50% back
        assertEq(client.balance, challengerBefore + 0.0025 ether);
    }

    // ─── Test 12: Resolve dispute — overturn outcome ─────────────────────────

    function test_ResolveDisputeOverturn() public {
        _stakeArbitrators();
        _openDispute();
        _voteAll(false); // 3 NO votes

        vm.warp(block.timestamp + 25 hours);

        uint256 challengerBefore = client.balance;

        dr.resolveDispute(JOB_ID);

        DisputeResolution.Dispute memory d = dr.getDispute(JOB_ID);
        assertEq(uint256(d.outcome), uint256(DisputeResolution.Outcome.Overturned));

        // Challenger gets bond back + 10% of bond pool
        // bondPool = 3 * (0.01/10) = 0.003 ETH; reward = 0.0003 ETH
        uint256 expectedReward = (3 * (0.01 ether / 10)) / 10;
        assertEq(client.balance, challengerBefore + 0.005 ether + expectedReward);
    }

    // ─── Test 13: Treasury accumulation and withdrawal ───────────────────────

    function test_TreasuryWithdrawal() public {
        _stakeArbitrators();
        _openDispute();
        _voteAll(true);
        vm.warp(block.timestamp + 25 hours);
        dr.resolveDispute(JOB_ID);

        uint256 treasury = dr.treasuryBalance();
        assertTrue(treasury > 0);

        address recipient = address(0xFEE);
        vm.prank(owner);
        dr.withdrawTreasury(recipient);

        assertEq(dr.treasuryBalance(), 0);
        assertEq(recipient.balance, treasury);
    }

    // ─── Test 14: Non-owner treasury withdrawal reverts ──────────────────────

    function test_OnlyOwnerWithdrawTreasury() public {
        vm.prank(stranger);
        vm.expectRevert(DisputeResolution.Unauthorized.selector);
        dr.withdrawTreasury(stranger);
    }

    // ─── Test 15: Resolve with insufficient votes → expired ──────────────────

    function test_ResolveExpiredOnInsufficientVotes() public {
        _stakeArbitrators();
        _openDispute();

        // Only 2 votes (below MIN_VOTES=3)
        vm.prank(arb1); dr.vote(JOB_ID, true);
        vm.prank(arb2); dr.vote(JOB_ID, false);

        vm.warp(block.timestamp + 25 hours);

        uint256 challengerBefore = client.balance;
        dr.resolveDispute(JOB_ID);

        DisputeResolution.Dispute memory d = dr.getDispute(JOB_ID);
        assertEq(uint256(d.state), uint256(DisputeResolution.DisputeState.Expired));
        // Challenger's bond fully refunded
        assertEq(client.balance, challengerBefore + 0.005 ether);
    }

    // ─── Test 16: Cannot resolve twice ───────────────────────────────────────

    function test_CannotResolveTwice() public {
        _stakeArbitrators();
        _openDispute();
        _voteAll(true);
        vm.warp(block.timestamp + 25 hours);
        dr.resolveDispute(JOB_ID);

        vm.expectRevert(DisputeResolution.NotResolvable.selector);
        dr.resolveDispute(JOB_ID);
    }

    // ─── Test 17: Cannot open duplicate dispute ───────────────────────────────

    function test_CannotOpenDuplicateDispute() public {
        _openDispute();

        vm.prank(provider);
        vm.expectRevert(DisputeResolution.AlreadyVoted.selector);
        dr.openDispute{value: 0.005 ether}(JOB_ID);
    }

    // ─── Test 18: Stranger cannot open dispute ────────────────────────────────

    function test_StrangerCannotOpenDispute() public {
        vm.prank(stranger);
        vm.expectRevert(DisputeResolution.NotEligible.selector);
        dr.openDispute{value: 0.005 ether}(JOB_ID);
    }

    // ─── Test 19: Staked arbitrator can open dispute ──────────────────────────

    function test_StakedArbitratorCanOpenDispute() public {
        vm.prank(arb1);
        dr.stakeAsArbitrator{value: 0.01 ether}();

        vm.prank(arb1);
        dr.openDispute{value: 0.005 ether}(JOB_ID);

        DisputeResolution.Dispute memory d = dr.getDispute(JOB_ID);
        assertEq(d.challenger, arb1);
    }

    // ─── Test 20: Fuzz — stake any valid amount ───────────────────────────────

    function testFuzz_StakeAndWithdraw(uint96 amount) public {
        // Bound to [MIN_ARBITRATOR_STAKE, 5 ether] to stay within deal budget
        uint256 stake = bound(uint256(amount), 0.01 ether, 5 ether);
        vm.deal(arb1, stake + 1 ether);

        vm.prank(arb1);
        dr.stakeAsArbitrator{value: stake}();
        assertEq(dr.arbitratorStake(arb1), stake);
        assertTrue(dr.isArbitrator(arb1));

        uint256 before = arb1.balance;
        vm.prank(arb1);
        dr.withdrawArbitratorStake();
        assertEq(arb1.balance, before + stake);
        assertFalse(dr.isArbitrator(arb1));
    }
}
