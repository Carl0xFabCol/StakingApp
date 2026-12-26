// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Staking} from "../src/Staking.sol";
import {StakingToken} from "../src/StakingToken.sol";
import {FeeSourceMock} from "./Mocks.sol";

/// Stakes, leaves, claims, pays fees and breaks the marketplace in any order.
contract StakingHandler is Test {
    Staking public immutable staking;
    StakingToken public immutable token;
    FeeSourceMock public immutable core;
    FeeSourceMock public immutable bids;
    address[4] public users;
    uint256 public calls;
    uint256 public paidIn;

    constructor(address owner) {
        token = new StakingToken("StakingToken", "STK");
        core = new FeeSourceMock();
        bids = new FeeSourceMock();
        staking = new Staking(address(token), address(core), address(bids), owner, 1);
        for (uint256 i; i < users.length; ++i) {
            users[i] = address(uint160(uint256(keccak256(abi.encode("staker", i)))));
            vm.startPrank(users[i]);
            token.mint(100_000_000 ether);
            token.approve(address(staking), type(uint256).max);
            vm.stopPrank();
        }
    }

    modifier counted() {
        ++calls;
        _;
    }

    function stake(uint256 seed, uint256 amount) external counted {
        address user = users[seed % 4];
        uint256 balance = token.balanceOf(user);
        if (balance == 0) return;
        vm.prank(user);
        staking.stake(bound(amount, 1, balance));
    }

    function requestWithdraw(uint256 seed, uint256 amount, bool all) external counted {
        address user = users[seed % 4];
        uint256 staked = staking.userBalance(user);
        if (staked == 0) return;
        vm.prank(user);
        staking.requestWithdraw(all ? staked : bound(amount, 1, staked));
    }

    function withdraw(uint256 seed) external counted {
        address user = users[seed % 4];
        (uint256 balance, uint256 unlockTimestamp) = staking.userLockedBalance(user);
        if (balance == 0 || block.timestamp < unlockTimestamp) return;
        vm.prank(user);
        staking.withdraw(balance);
    }

    /// Whoever is owed something can always take it.
    function claim(uint256 seed) external counted {
        address user = users[seed % 4];
        uint256 owed = staking.claimable(user);
        if (owed == 0) return;
        uint256 before = user.balance;
        vm.prank(user);
        staking.claimRewards();
        // Collecting may also share out a rounding leftover: under one wei per whole token staked.
        assertGe(user.balance - before, owed);
        assertLe(user.balance - before, owed + 1e9);
    }

    function fee(uint256 amount, bool fromBid) external counted {
        amount = bound(amount, 1, 100 ether);
        paidIn += amount;
        vm.deal(address(this), amount);
        (fromBid ? bids : core).credit{value: amount}(address(staking));
    }

    function send(uint256 amount) external counted {
        amount = bound(amount, 1, 100 ether);
        paidIn += amount;
        vm.deal(address(this), amount);
        (bool ok,) = address(staking).call{value: amount}("");
        require(ok);
    }

    function collect() external counted {
        staking.collectFees();
    }

    function breakCore(bool value) external counted {
        core.setBroken(value);
    }

    function wait_(uint256 time) external counted {
        skip(bound(time, 1, 8 days));
    }
}

contract StakingInvariants is Test {
    StakingHandler internal handler;
    Staking internal staking;

    function setUp() public {
        vm.warp(1_700_000_000);
        handler = new StakingHandler(address(this));
        staking = handler.staking();
        targetContract(address(handler));
    }

    /// The tokens held are exactly those staked or waiting.
    function invariant_EveryTokenIsAccountedFor() public view {
        uint256 staked;
        uint256 locked;
        for (uint256 i; i < 4; ++i) {
            address user = handler.users(i);
            (uint256 waiting,) = staking.userLockedBalance(user);
            staked += staking.userBalance(user);
            locked += waiting;
        }
        assertEq(staking.totalStaked(), staked);
        assertEq(handler.token().balanceOf(address(staking)), staked + locked);
    }

    /// The ETH held always covers what is owed, and none is left without an owner.
    function invariant_EveryWeiIsAccountedFor() public {
        staking.collectFees(); // brings the figures up to date
        uint256 known = staking.undistributed();
        uint256 claimed;
        for (uint256 i; i < 4; ++i) {
            known += staking.earned(handler.users(i));
            claimed += staking.claimedRewards(handler.users(i));
        }
        uint256 balance = address(staking).balance;
        assertGe(balance, known, "owes more than it has");
        // Only rounding may be missing: a few wei per call.
        assertLe(balance - known, 6 * (handler.calls() + 1), "lost ETH");
        assertEq(balance + claimed + staking.pendingFees(), handler.paidIn(), "ETH in and out");
    }

    function invariant_StreamNeverExceedsItsDuration() public view {
        assertLe(staking.streamLeft(), staking.REWARDS_DURATION());
    }
}
