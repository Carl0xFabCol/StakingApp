// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Staking} from "../src/Staking.sol";

interface IBuyer {
    function onBought() external;
}

/// Pays like MarketplaceCore and MarketplaceBids: notes what it owes, and only the account itself can pull it.
contract FeeSourceMock is ReentrancyGuard {
    mapping(address => uint256) public pendingWithdrawals;
    bool public broken;

    function credit(address account) external payable {
        pendingWithdrawals[account] += msg.value;
    }

    /// A sale: it calls the buyer while the contract is locked.
    function sell(address feeReceiver, IBuyer buyer) external payable nonReentrant {
        pendingWithdrawals[feeReceiver] += msg.value;
        buyer.onBought();
    }

    function setBroken(bool value) external {
        broken = value;
    }

    function withdraw() external nonReentrant {
        require(!broken, "broken");
        uint256 amount = pendingWithdrawals[msg.sender];
        require(amount != 0, "nothing");
        pendingWithdrawals[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "refused");
    }
}

/// Returns false instead of reverting.
contract SilentToken {
    function transferFrom(address, address, uint256) external pure returns (bool) {
        return false;
    }
}

/// Calls the staking contract from inside a sale, or when it is paid.
contract Attacker is IBuyer {
    Staking private immutable staking;
    bytes private onEth;
    bytes private onSale;
    bool public reentered;

    constructor(Staking staking_) {
        staking = staking_;
        staking_.stakingToken().approve(address(staking_), type(uint256).max);
    }

    function set(bytes calldata onEth_, bytes calldata onSale_) external {
        onEth = onEth_;
        onSale = onSale_;
    }

    function run(bytes calldata data) external returns (bool ok) {
        (ok,) = address(staking).call(data);
    }

    function onBought() external {
        (bool ok,) = address(staking).call(onSale);
        require(ok, "call from the sale failed");
    }

    receive() external payable {
        if (onEth.length != 0) (reentered,) = address(staking).call(onEth);
    }
}

/// Has no way to receive ETH.
contract RefusingStaker {
    function run(Staking staking, bytes calldata data) external returns (bool ok) {
        staking.stakingToken().approve(address(staking), type(uint256).max);
        (ok,) = address(staking).call(data);
    }
}
