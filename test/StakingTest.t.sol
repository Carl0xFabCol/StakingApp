// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Staking} from "../src/Staking.sol";
import {StakingToken} from "../src/StakingToken.sol";
import {Attacker, FeeSourceMock, RefusingStaker, SilentToken} from "./Mocks.sol";

/// The names S-xx and N-xx are the findings of AUDIT.md.
contract StakingTest is Test {
    StakingToken internal token;
    FeeSourceMock internal core;
    FeeSourceMock internal bids;
    Staking internal staking;

    address internal owner = makeAddr("owner");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    uint256 internal constant MIN_STAKE = 1 ether;
    uint256 internal constant STAKE = 100 ether;
    uint256 internal constant FUNDS = 1_000_000 ether;
    uint256 internal constant WEEK = 7 days;
    /// Rounding: far less than the gas of any transaction.
    uint256 internal constant DUST = 1e6;

    function setUp() public {
        vm.warp(1_700_000_000);
        token = new StakingToken("StakingToken", "STK");
        core = new FeeSourceMock();
        bids = new FeeSourceMock();
        staking = new Staking(address(token), address(core), address(bids), owner, MIN_STAKE);
        address[2] memory users = [alice, bob];
        for (uint256 i; i < 2; ++i) {
            vm.startPrank(users[i]);
            token.mint(FUNDS);
            token.approve(address(staking), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _stake(address user, uint256 amount) internal {
        vm.prank(user);
        staking.stake(amount);
    }

    function _leave(address user, uint256 amount) internal {
        vm.prank(user);
        staking.requestWithdraw(amount);
    }

    function _claim(address user) internal {
        vm.prank(user);
        staking.claimRewards();
    }

    function _claimNothing(address user) internal {
        vm.prank(user);
        vm.expectRevert(Staking.NoRewards.selector);
        staking.claimRewards();
    }

    function _send(uint256 amount) internal {
        vm.deal(address(this), amount);
        (bool ok,) = address(staking).call{value: amount}("");
        assertTrue(ok);
    }

    function _fee(FeeSourceMock source, uint256 amount) internal {
        vm.deal(address(this), amount);
        source.credit{value: amount}(address(staking));
    }

    // ─── Fees become rewards ────────────────────────────────────────────────────

    /// S-02: the marketplace only pays the receiver itself, so the contract goes for the fees.
    function test_S02_FeesOfBothSourcesReachTheStakers() public {
        _stake(alice, STAKE);
        _stake(bob, 3 * STAKE);
        _fee(core, 3 ether);
        _fee(bids, 1 ether);
        assertEq(staking.pendingFees(), 4 ether);

        staking.collectFees();
        assertEq(staking.pendingFees(), 0);
        assertEq(address(staking).balance, 4 ether);
        assertEq(staking.undistributed(), 4 ether);

        skip(WEEK);
        _claim(alice);
        _claim(bob);
        assertApproxEqAbs(alice.balance, 1 ether, DUST);
        assertApproxEqAbs(bob.balance, 3 ether, DUST);
        assertEq(staking.claimedRewards(alice), alice.balance);
    }

    function test_AnyoneCanSendRewards() public {
        _stake(alice, STAKE);
        vm.expectEmit(address(staking));
        emit Staking.EthReceived(address(this), 7 ether);
        _send(7 ether);
        assertEq(staking.earned(alice), 0);
        skip(1 days);
        assertApproxEqAbs(staking.earned(alice), 1 ether, DUST);
        skip(6 days);
        assertApproxEqAbs(staking.earned(alice), 7 ether, DUST);
        skip(365 days);
        assertApproxEqAbs(staking.earned(alice), 7 ether, DUST);
    }

    function test_StakingLeavingAndClaimingCollect() public {
        _fee(core, 1 ether);
        _stake(alice, STAKE);
        assertEq(address(staking).balance, 1 ether);
        _fee(core, 1 ether);
        _leave(alice, 1 ether);
        assertEq(address(staking).balance, 2 ether);
        skip(1 days);
        _fee(bids, 1 ether);
        _claim(alice);
        assertEq(address(staking).balance + alice.balance, 3 ether);
    }

    function test_EmptyPaymentChangesNothing() public {
        _send(0);
        assertEq(staking.streamLeft(), 0);
        assertEq(staking.undistributed(), 0);
    }

    // ─── The findings of the first report ───────────────────────────────────────

    /// S-01: a stake that has left takes no share, however many times it comes and goes.
    function test_S01_LeavingStopsTheDilution() public {
        _stake(alice, STAKE);
        for (uint256 i; i < 10; ++i) {
            _stake(bob, 10_000 ether);
            _leave(bob, 10_000 ether);
        }
        assertEq(staking.totalStaked(), STAKE);
        _send(10 ether);
        skip(WEEK);
        assertApproxEqAbs(staking.earned(alice), 10 ether, DUST);
        assertEq(staking.earned(bob), 0);
    }

    /// S-03: with nobody staking, rewards wait instead of bouncing.
    function test_S03_RewardsWaitWhenNobodyStakes() public {
        _send(1 ether);
        _fee(core, 1 ether);
        staking.collectFees();
        skip(100 days);
        staking.collectFees();
        assertEq(staking.undistributed(), 2 ether);
        assertEq(staking.streamLeft(), WEEK);

        _stake(alice, STAKE);
        assertEq(staking.earned(alice), 0);
        skip(WEEK);
        assertApproxEqAbs(staking.earned(alice), 2 ether, DUST);
    }

    /// S-03: the clock also stops when everybody leaves half way.
    function test_S03_RewardsStopWhenEverybodyLeaves() public {
        _stake(alice, STAKE);
        _send(7 ether);
        skip(2 days);
        _leave(alice, STAKE);
        skip(50 days);
        assertApproxEqAbs(staking.earned(alice), 2 ether, DUST);

        _stake(bob, STAKE);
        skip(5 days);
        assertApproxEqAbs(staking.earned(alice), 2 ether, DUST);
        assertApproxEqAbs(staking.earned(bob), 5 ether, DUST);
    }

    /// S-04: the owner cannot trap a stake.
    function test_S04_LockDurationHasLimits() public {
        bytes memory refusal = abi.encodeWithSelector(Staking.InvalidLockDuration.selector, 1 days, 30 days);
        vm.startPrank(owner);
        vm.expectRevert(refusal);
        staking.changeLockDuration(30 days + 1);
        vm.expectRevert(refusal);
        staking.changeLockDuration(1 days - 1);
        staking.changeLockDuration(1 days);
        vm.expectEmit(address(staking));
        emit Staking.LockDurationChanged(30 days);
        staking.changeLockDuration(30 days);
        vm.stopPrank();
        assertEq(staking.lockDuration(), 30 days);
    }

    function test_S04_NewDurationLeavesOldRequestsAlone() public {
        _stake(alice, STAKE);
        _leave(alice, STAKE);
        vm.prank(owner);
        staking.changeLockDuration(30 days);
        skip(7 days);
        vm.prank(alice);
        staking.withdraw(STAKE);
        assertEq(token.balanceOf(alice), FUNDS);
    }

    /// S-05: a new request pays out what had already served its wait.
    function test_S05_NewRequestReleasesUnlockedTokens() public {
        _stake(alice, STAKE);
        _leave(alice, 90 ether);
        skip(7 days);
        _leave(alice, 1 ether);
        assertEq(token.balanceOf(alice), FUNDS - STAKE + 90 ether);
        (uint256 balance, uint256 unlockTimestamp) = staking.userLockedBalance(alice);
        assertEq(balance, 1 ether);
        assertEq(unlockTimestamp, block.timestamp + 7 days);
    }

    function test_S05_NewRequestRestartsTheRest() public {
        _stake(alice, STAKE);
        _leave(alice, 90 ether);
        skip(3 days);
        vm.expectEmit(address(staking));
        emit Staking.RequestWithdraw(alice, 1 ether, block.timestamp + 7 days);
        _leave(alice, 1 ether);
        (uint256 balance, uint256 unlockTimestamp) = staking.userLockedBalance(alice);
        assertEq(balance, 91 ether);
        assertEq(unlockTimestamp, block.timestamp + 7 days);
    }

    /// S-06: a token that returns false gives no stake.
    function test_S06_FailedTransferIsNotAStake() public {
        SilentToken silent = new SilentToken();
        Staking other = new Staking(address(silent), address(core), address(bids), owner, 0);
        vm.expectRevert(abi.encodeWithSelector(SafeERC20.SafeERC20FailedOperation.selector, address(silent)));
        other.stake(1 ether);
    }

    /// S-08: ownership moves in two steps.
    function test_S08_OwnershipMovesInTwoSteps() public {
        vm.prank(owner);
        staking.transferOwnership(alice);
        assertEq(staking.owner(), owner);
        vm.prank(alice);
        staking.acceptOwnership();
        assertEq(staking.owner(), alice);
    }

    // ─── The findings of the second report ──────────────────────────────────────

    /// N-01: the first to stake, with one token, does not take what was waiting.
    function test_N01_FirstStakerDoesNotTakeItAll() public {
        _send(10 ether);
        _stake(bob, MIN_STAKE);
        _claimNothing(bob);

        skip(1 hours);
        _stake(alice, 99 * MIN_STAKE);
        skip(WEEK);
        // One hour of 168 alone, and 1% of the rest.
        uint256 alone = uint256(10 ether) / 168;
        assertApproxEqAbs(staking.earned(bob), alone + (10 ether - alone) / 100, DUST);
    }

    /// N-02: staking, waiting for a payment, claiming and leaving in one block takes nothing.
    function test_N02_SandwichTakesNothing() public {
        _stake(alice, STAKE);
        _stake(bob, 9_900 ether);
        _send(10 ether);
        _fee(core, 10 ether);
        _claimNothing(bob);
        _leave(bob, 9_900 ether);
        skip(WEEK);
        assertEq(staking.earned(bob), 0);
        assertEq(staking.pendingFees(), 0);
        assertApproxEqAbs(staking.earned(alice), 20 ether, DUST);
    }

    /// N-02: nor from inside a sale, while the marketplace is locked and cannot pay.
    function test_N02_StakingFromInsideASaleTakesNothing() public {
        _stake(alice, STAKE);
        Attacker attacker = new Attacker(staking);
        vm.prank(bob);
        assertTrue(token.transfer(address(attacker), 9_900 ether));
        attacker.set("", abi.encodeCall(Staking.stake, (9_900 ether)));

        vm.deal(address(this), 5 ether);
        core.sell{value: 5 ether}(address(staking), attacker);
        assertEq(staking.userBalance(address(attacker)), 9_900 ether);
        assertEq(staking.pendingFees(), 5 ether);

        staking.collectFees();
        assertFalse(attacker.run(abi.encodeCall(Staking.claimRewards, ())));
        assertTrue(attacker.run(abi.encodeCall(Staking.requestWithdraw, (9_900 ether))));
        skip(WEEK);
        assertEq(staking.earned(address(attacker)), 0);
        assertApproxEqAbs(staking.earned(alice), 5 ether, DUST);
    }

    /// Sending dust all the time does not delay the rewards.
    function test_DustDoesNotDelayTheRewards() public {
        _stake(alice, STAKE);
        _send(7 ether);
        for (uint256 i; i < 7 * 24; ++i) {
            skip(1 hours);
            _send(1);
        }
        assertApproxEqAbs(staking.earned(alice), 7 ether, 1e9);
    }

    function test_NewPaymentsAreWeighted() public {
        _stake(alice, STAKE);
        _send(7 ether);
        skip(6 days);
        // One ether with a day left and one with seven: four days on average.
        _send(1 ether);
        assertApproxEqAbs(staking.streamLeft(), 4 days, 1);
        assertApproxEqAbs(staking.earned(alice), 6 ether, DUST);
        skip(4 days);
        assertApproxEqAbs(staking.earned(alice), 8 ether, DUST);
    }

    // ─── A marketplace that fails ───────────────────────────────────────────────

    function test_BrokenMarketplaceTrapsNobody() public {
        _stake(alice, STAKE);
        _send(1 ether);
        _fee(core, 1 ether);
        core.setBroken(true);
        skip(WEEK);

        _stake(bob, STAKE);
        _claim(alice);
        assertApproxEqAbs(alice.balance, 1 ether, DUST);
        _leave(alice, STAKE);
        skip(7 days);
        vm.prank(alice);
        staking.withdraw(STAKE);
        assertEq(token.balanceOf(alice), FUNDS);

        // Nothing is lost either.
        core.setBroken(false);
        staking.collectFees();
        assertEq(staking.pendingFees(), 0);
        skip(WEEK);
        assertApproxEqAbs(staking.earned(bob), 1 ether, DUST);
    }

    // ─── Staking and leaving ────────────────────────────────────────────────────

    function test_StakeChecks() public {
        vm.startPrank(alice);
        vm.expectRevert(Staking.ZeroAmount.selector);
        staking.stake(0);
        vm.expectRevert(abi.encodeWithSelector(Staking.BelowMinimumStake.selector, MIN_STAKE));
        staking.stake(MIN_STAKE - 1);
        vm.expectEmit(address(staking));
        emit Staking.Staked(alice, MIN_STAKE);
        staking.stake(MIN_STAKE);
        vm.stopPrank();
        assertEq(staking.userBalance(alice), MIN_STAKE);
        assertEq(token.balanceOf(address(staking)), MIN_STAKE);
    }

    function test_WithdrawChecks() public {
        _stake(alice, STAKE);
        vm.startPrank(alice);
        vm.expectRevert(Staking.ZeroAmount.selector);
        staking.requestWithdraw(0);
        vm.expectRevert(abi.encodeWithSelector(Staking.StakeTooLow.selector, STAKE));
        staking.requestWithdraw(STAKE + 1);
        staking.requestWithdraw(STAKE);

        uint256 unlock = block.timestamp + 7 days;
        vm.warp(unlock - 1);
        vm.expectRevert(abi.encodeWithSelector(Staking.StillLocked.selector, unlock));
        staking.withdraw(STAKE);
        vm.warp(unlock);
        vm.expectRevert(abi.encodeWithSelector(Staking.LockedBalanceTooLow.selector, STAKE));
        staking.withdraw(STAKE + 1);
        vm.expectRevert(Staking.ZeroAmount.selector);
        staking.withdraw(0);
        staking.withdraw(40 ether);
        staking.withdraw(60 ether);
        vm.stopPrank();
        assertEq(token.balanceOf(alice), FUNDS);
        assertEq(token.balanceOf(address(staking)), 0);
    }

    function test_WaitingTokensEarnNothing() public {
        _stake(alice, STAKE);
        _stake(bob, STAKE);
        _send(7 ether);
        skip(2 days);
        _leave(bob, STAKE);
        skip(5 days);
        assertApproxEqAbs(staking.earned(alice), 6 ether, DUST);
        assertApproxEqAbs(staking.earned(bob), 1 ether, DUST);
    }

    // ─── Claiming ───────────────────────────────────────────────────────────────

    function test_ClaimIsPaidOnce() public {
        _stake(alice, STAKE);
        _stake(bob, STAKE);
        _send(2 ether);
        skip(WEEK);
        _claim(alice);
        _claimNothing(alice);
    }

    /// The fractions of a wei that a staker adds up over many payments are never paid with somebody else's ETH.
    function test_RoundingNeverOwesMoreThanItHas() public {
        _stake(alice, 1.5 ether);
        for (uint256 i; i < 50; ++i) {
            vm.deal(address(this), 2);
            (bool ok,) = address(staking).call{value: 2}("");
            assertTrue(ok);
            skip(WEEK);
            staking.collectFees();
            assertGe(address(staking).balance, staking.earned(alice) + staking.undistributed());
        }
    }

    function test_ReentrantClaimIsPaidOnce() public {
        Attacker attacker = new Attacker(staking);
        vm.prank(bob);
        assertTrue(token.transfer(address(attacker), STAKE));
        assertTrue(attacker.run(abi.encodeCall(Staking.stake, (STAKE))));
        attacker.set(abi.encodeCall(Staking.claimRewards, ()), "");
        _stake(alice, STAKE);
        _send(2 ether);
        skip(WEEK);
        assertTrue(attacker.run(abi.encodeCall(Staking.claimRewards, ())));
        assertFalse(attacker.reentered());
        assertApproxEqAbs(address(attacker).balance, 1 ether, DUST);
        assertApproxEqAbs(staking.earned(alice), 1 ether, DUST);
    }

    function test_StakerThatRefusesEthKeepsItsTokens() public {
        RefusingStaker refusing = new RefusingStaker();
        vm.prank(bob);
        assertTrue(token.transfer(address(refusing), STAKE));
        assertTrue(refusing.run(staking, abi.encodeCall(Staking.stake, (STAKE))));
        _send(1 ether);
        skip(WEEK);
        assertFalse(refusing.run(staking, abi.encodeCall(Staking.claimRewards, ())));
        assertTrue(refusing.run(staking, abi.encodeCall(Staking.requestWithdraw, (STAKE))));
        skip(7 days);
        assertTrue(refusing.run(staking, abi.encodeCall(Staking.withdraw, (STAKE))));
        assertEq(token.balanceOf(address(refusing)), STAKE);
    }

    // ─── Owner ──────────────────────────────────────────────────────────────────

    function test_OnlyOwnerChangesTheRules() public {
        bytes memory refusal = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice);
        vm.startPrank(alice);
        vm.expectRevert(refusal);
        staking.changeLockDuration(2 days);
        vm.expectRevert(refusal);
        staking.changeMinStakingAmount(0);
        vm.stopPrank();

        vm.expectEmit(address(staking));
        emit Staking.MinStakingAmountChanged(5 ether);
        vm.prank(owner);
        staking.changeMinStakingAmount(5 ether);
        assertEq(staking.minStakingAmount(), 5 ether);
    }

    function test_ConstructorNeedsContracts() public {
        vm.expectRevert(Staking.InvalidAddress.selector);
        new Staking(alice, address(core), address(bids), owner, 0);
        vm.expectRevert(Staking.InvalidAddress.selector);
        new Staking(address(token), address(0), address(bids), owner, 0);
        vm.expectRevert(Staking.InvalidAddress.selector);
        new Staking(address(token), address(core), address(0), owner, 0);
    }

    // ─── Any amounts ────────────────────────────────────────────────────────────

    function testFuzz_SharesAreProportional(uint256 a, uint256 b, uint256 reward) public {
        a = bound(a, MIN_STAKE, FUNDS);
        b = bound(b, MIN_STAKE, FUNDS);
        reward = bound(reward, 1, 1_000 ether);
        _stake(alice, a);
        _stake(bob, b);
        _send(reward);
        skip(WEEK);
        uint256 dust = (a + b) / 1e18 + 1;
        assertLe(staking.earned(alice), (reward * a) / (a + b));
        assertApproxEqAbs(staking.earned(alice), (reward * a) / (a + b), dust);
        assertApproxEqAbs(staking.earned(bob), (reward * b) / (a + b), dust);
    }

    function testFuzz_ClaimPaysWhatClaimableSays(uint256 a, uint256 b, uint256 sent, uint256 fee, uint256 time) public {
        _stake(alice, bound(a, MIN_STAKE, FUNDS));
        _stake(bob, bound(b, MIN_STAKE, FUNDS));
        _send(bound(sent, 1 ether, 100 ether));
        skip(bound(time, 1 hours, 10 days));
        _fee(core, bound(fee, 0, 100 ether));
        uint256 promised = staking.claimable(alice);
        _claim(alice);
        // Collecting may also share out a rounding leftover.
        assertApproxEqAbs(alice.balance, promised, 2 * DUST);
        assertGe(alice.balance, promised);
    }

    /// Touching the contract half way gives the same as leaving it alone.
    function testFuzz_UpdatesDoNotChangeTheRewards(uint256 reward, uint256[5] calldata waits) public {
        reward = bound(reward, 1 ether, 1_000 ether);
        _stake(alice, STAKE);
        _stake(bob, STAKE);
        _send(reward);
        uint256 start = block.timestamp;
        for (uint256 i; i < 5; ++i) {
            skip(bound(waits[i], 0, 1 days));
            staking.collectFees();
            uint256 expected = (reward * (block.timestamp - start)) / WEEK / 2;
            assertApproxEqAbs(staking.earned(alice), expected, DUST);
        }
    }
}
