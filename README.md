# Staking Smart Contract

Stake an ERC20 token and earn, in ETH, the fees of a marketplace. Made to be the fee receiver of [nft-marketplace](https://github.com/Carl0xFabCol/nft-marketplace), and any other ETH sent to it is a reward too.

Reviewed in [AUDIT.md](AUDIT.md). It is an internal review: get a third-party audit before the contract holds real money.

## ⚙️ How It Works

1. **Staking**
   Approve the contract and call `stake(amount)`.

2. **Rewards**
   Fees come in with `collectFees()`, which anyone can call and which also runs on every stake, unstake and claim. ETH can also be sent directly. Each payment is shared out second by second over 7 days, in proportion to what each one has staked. With nobody staking, it waits.

3. **Claiming**
   `claimRewards()` pays what `claimable(user)` says, at any time.

4. **Withdraw Request**
   `requestWithdraw(amount)` stops earning with those tokens and starts a wait of 7 days. The owner can set it between 1 and 30 days, for new requests only.

5. **Withdraw**
   After the wait, `withdraw(amount)` sends the tokens back.

The owner can change the wait and the minimum stake. It cannot touch the stakes or the rewards.

## 🔌 Using It in a Marketplace

```solidity
new Staking(stakingToken, core, bids, owner, minStakingAmount)
```

`core` and `bids` are the two contracts that owe the fees. Each needs `pendingWithdrawals(address)` and `withdraw()`. Then set the staking contract as the fee receiver of the marketplace.

In nft-marketplace:

1. Copy `src/Staking.sol` over `packages/contracts/foundry/src/Staking.sol`. The constructor is the same, so `DeployStaking` needs no changes.
2. Update `test/Staking.t.sol`, which expects payments to be handed out at once, and generate the ABIs again.
3. Run `DeployStaking` with `ROUTE_FEES=true`.

`StakingToken` is only for tests: anyone can mint it.

## 🧪 Development

```bash
git clone --recurse-submodules https://github.com/Carl0xFabCol/StakingApp
cd StakingApp
forge test
```

## License

[MIT](LICENSE)
