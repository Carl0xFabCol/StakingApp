// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice MarketplaceCore and MarketplaceBids: they note what they owe, and only the account itself can pull it.
interface IFeeSource {
    function pendingWithdrawals(address account) external view returns (uint256);
    function withdraw() external;
}

/**
 * @title Staking
 * @notice Stake an ERC-20 and earn, in ETH, the fees of a marketplace.
 * @dev Meant to be the `feeReceiver` of the marketplace. Any other ETH sent here is a reward too.
 *      All the ETH that arrives is paid out second by second, over REWARDS_DURATION, to those staking at each
 *      moment. Staking right before a payment, or being the first to stake, takes nothing by itself.
 *      The staking token must be a plain ERC-20: no transfer fees, no rebasing.
 *      See AUDIT.md.
 */
contract Staking is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    struct LockedBalance {
        uint256 balance;
        uint256 unlockTimestamp;
    }

    uint256 public constant MIN_LOCK_DURATION = 1 days;
    uint256 public constant MAX_LOCK_DURATION = 30 days;
    /// @notice How long a payment takes to be shared out.
    uint256 public constant REWARDS_DURATION = 7 days;
    uint256 private constant PRECISION = 1e18;

    IERC20 public immutable stakingToken;
    IFeeSource public immutable core;
    IFeeSource public immutable bids;

    uint256 public minStakingAmount;
    uint256 public lockDuration = 7 days;
    uint256 public totalStaked;
    uint256 public rewardPerToken;
    /// @notice ETH still to be shared out, as of `lastUpdate`.
    uint256 public undistributed;
    /// @notice Seconds until all of `undistributed` is shared out, as of `lastUpdate`. They only pass while somebody stakes.
    uint256 public streamLeft;
    uint256 public lastUpdate;

    mapping(address => uint256) public userBalance;
    mapping(address => LockedBalance) public userLockedBalance;
    mapping(address => uint256) public claimedRewards;
    mapping(address => uint256) public rewards;
    mapping(address => uint256) public rewardPerTokenPaid;

    event Staked(address indexed user, uint256 amount);
    event RequestWithdraw(address indexed user, uint256 amount, uint256 unlockTimestamp);
    event Withdrawn(address indexed user, uint256 amount);
    event EthReceived(address indexed from, uint256 amount);
    event RewardsClaimed(address indexed user, uint256 amount);
    event LockDurationChanged(uint256 newDuration);
    event MinStakingAmountChanged(uint256 newAmount);

    error InvalidAddress();
    error ZeroAmount();
    error BelowMinimumStake(uint256 minimum);
    error StakeTooLow(uint256 staked);
    error LockedBalanceTooLow(uint256 locked);
    error StillLocked(uint256 unlockTimestamp);
    error NoRewards();
    error InvalidLockDuration(uint256 minimum, uint256 maximum);
    error TransferFailed();

    constructor(address stakingToken_, address core_, address bids_, address owner_, uint256 minStakingAmount_)
        Ownable(owner_)
    {
        // An address without code would make every stake and every withdrawal request fail.
        if (stakingToken_.code.length == 0 || core_.code.length == 0 || bids_.code.length == 0) {
            revert InvalidAddress();
        }
        stakingToken = IERC20(stakingToken_);
        core = IFeeSource(core_);
        bids = IFeeSource(bids_);
        minStakingAmount = minStakingAmount_;
        lastUpdate = block.timestamp;
    }

    /// @dev Brings in the fees and settles what `user` has earned until now, before its stake changes.
    modifier updateRewards(address user) {
        _collectFees();
        rewards[user] = _earnedAt(user, rewardPerToken);
        rewardPerTokenPaid[user] = rewardPerToken;
        _;
    }

    // ─── Staking ────────────────────────────────────────────────────────────────

    /// @notice Stakes `amount`, which has to be approved first. It earns from this moment on.
    function stake(uint256 amount) external nonReentrant updateRewards(msg.sender) {
        if (amount == 0) revert ZeroAmount();
        if (amount < minStakingAmount) revert BelowMinimumStake(minStakingAmount);
        totalStaked += amount;
        userBalance[msg.sender] += amount;
        emit Staked(msg.sender, amount);
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
    }

    /// @notice Stops earning with `amount` and starts its wait. Tokens that already served theirs are sent right away.
    /// @dev Tokens still waiting start again, together with the new ones.
    function requestWithdraw(uint256 amount) external nonReentrant updateRewards(msg.sender) {
        if (amount == 0) revert ZeroAmount();
        uint256 staked = userBalance[msg.sender];
        if (amount > staked) revert StakeTooLow(staked);

        LockedBalance storage locked = userLockedBalance[msg.sender];
        uint256 ready = block.timestamp >= locked.unlockTimestamp ? locked.balance : 0;
        uint256 unlockTimestamp = block.timestamp + lockDuration;

        totalStaked -= amount;
        userBalance[msg.sender] = staked - amount;
        locked.balance = locked.balance - ready + amount;
        locked.unlockTimestamp = unlockTimestamp;
        emit RequestWithdraw(msg.sender, amount, unlockTimestamp);

        if (ready != 0) _sendTokens(ready);
    }

    /// @notice Sends back tokens that have finished waiting. It never depends on the marketplace.
    function withdraw(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        LockedBalance storage locked = userLockedBalance[msg.sender];
        if (amount > locked.balance) revert LockedBalanceTooLow(locked.balance);
        if (block.timestamp < locked.unlockTimestamp) revert StillLocked(locked.unlockTimestamp);
        locked.balance -= amount;
        _sendTokens(amount);
    }

    function _sendTokens(uint256 amount) private {
        emit Withdrawn(msg.sender, amount);
        stakingToken.safeTransfer(msg.sender, amount);
    }

    // ─── Rewards ────────────────────────────────────────────────────────────────

    /// @notice Sends the caller all the ETH it has earned until now.
    function claimRewards() external nonReentrant updateRewards(msg.sender) {
        uint256 amount = rewards[msg.sender];
        if (amount == 0) revert NoRewards();
        rewards[msg.sender] = 0;
        claimedRewards[msg.sender] += amount;
        emit RewardsClaimed(msg.sender, amount);
        (bool success,) = msg.sender.call{value: amount}("");
        if (!success) revert TransferFailed();
    }

    /// @notice Brings in the fees the marketplace owes and starts sharing them out. Anyone can call it.
    function collectFees() external nonReentrant {
        _collectFees();
    }

    /// @notice Any ETH sent here is a reward for the stakers.
    receive() external payable {
        _accrue();
        if (msg.value != 0) {
            // What was left keeps its time and the new part gets the whole duration, each by its weight.
            // Starting again from zero would let anyone delay the rewards forever by sending 1 wei.
            uint256 total = undistributed + msg.value;
            streamLeft = (undistributed * streamLeft + msg.value * REWARDS_DURATION) / total;
            undistributed = total;
        }
        emit EthReceived(msg.sender, msg.value);
    }

    /// @notice What claimRewards would pay `user` now.
    function claimable(address user) external view returns (uint256) {
        return earned(user);
    }

    /// @notice What `user` has earned until now and has not claimed.
    function earned(address user) public view returns (uint256) {
        (uint256 perToken,,) = _released();
        return _earnedAt(user, rewardPerToken + perToken);
    }

    /// @notice Fees that wait in the marketplace for someone to collect them.
    function pendingFees() external view returns (uint256) {
        return core.pendingWithdrawals(address(this)) + bids.pendingWithdrawals(address(this));
    }

    function _earnedAt(address user, uint256 perToken) private view returns (uint256) {
        return (userBalance[user] * (perToken - rewardPerTokenPaid[user])) / PRECISION + rewards[user];
    }

    function _collectFees() private {
        _pull(core);
        _pull(bids);
        _accrue();
    }

    /// @dev A marketplace that fails, or that is in the middle of a sale, must not keep anybody from leaving.
    ///      The fees stay there for the next time.
    function _pull(IFeeSource source) private {
        if (source.pendingWithdrawals(address(this)) == 0) return;
        try source.withdraw() {} catch {}
    }

    /// @dev Shares out what corresponds to the time since the last update.
    function _accrue() private {
        (uint256 perToken, uint256 amount, uint256 left) = _released();
        rewardPerToken += perToken;
        undistributed -= amount;
        streamLeft = left;
        lastUpdate = block.timestamp;
    }

    /// @return perToken what each staked token has earned since `lastUpdate`, scaled by PRECISION
    /// @return amount the ETH that takes out of `undistributed`
    /// @return left the new `streamLeft`
    function _released() private view returns (uint256 perToken, uint256 amount, uint256 left) {
        // With nobody staking the clock stops, and nothing is lost.
        if (totalStaked == 0) return (0, 0, streamLeft);

        uint256 elapsed = block.timestamp - lastUpdate;
        if (elapsed >= streamLeft) {
            amount = undistributed;
        } else {
            amount = (undistributed * elapsed) / streamLeft;
            left = streamLeft - elapsed;
        }
        perToken = (amount * PRECISION) / totalStaked;
        // What cannot be shared out exactly stays for later. Rounded up, because over several payments
        // the stakers can add up the fractions of a wei.
        amount = Math.ceilDiv(perToken * totalStaked, PRECISION);
    }

    // ─── Owner ──────────────────────────────────────────────────────────────────

    /// @notice Applies to requests from now on. Those already waiting keep their date.
    function changeLockDuration(uint256 newDuration) external onlyOwner {
        if (newDuration < MIN_LOCK_DURATION || newDuration > MAX_LOCK_DURATION) {
            revert InvalidLockDuration(MIN_LOCK_DURATION, MAX_LOCK_DURATION);
        }
        lockDuration = newDuration;
        emit LockDurationChanged(newDuration);
    }

    /// @notice Only affects new stakes.
    function changeMinStakingAmount(uint256 newAmount) external onlyOwner {
        minStakingAmount = newAmount;
        emit MinStakingAmountChanged(newAmount);
    }
}
