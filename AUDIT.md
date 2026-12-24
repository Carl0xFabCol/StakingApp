# Second audit of StakingApp

What was reviewed, on 2026-12-24:

- `src/Staking.sol` and `src/StakingToken.sol` of this repository at commit `caf8701`, the subject of the [first report](https://github.com/Carl0xFabCol/nft-marketplace/blob/main/docs/STAKING_AUDIT.md).
- The corrected version that the first report led to, `packages/contracts/foundry/src/Staking.sol` of [nft-marketplace](https://github.com/Carl0xFabCol/nft-marketplace) at commit `20b7448`.

This is an internal review by an AI assistant, not a third-party audit. Get one before the contract holds real money.

**Result:** neither version should be deployed. The first still had all the findings of the first report. The second fixed them, but handed out each payment at once, which left two ways to take the rewards of others (N-01 and N-02). `src/Staking.sol` in this repository now fixes both reports, and no finding is left open. What it does not protect from is listed [below](#what-stays-as-it-is).

## New findings

Both were reproduced with a test against the version of the marketplace, whose own tests all pass.

| | Severity | Finding | State |
|---|---|---|---|
| N-01 | High | The first to stake takes everything that was waiting | Fixed |
| N-02 | Medium | A payment can be sandwiched in one block | Fixed |
| N-03 | Medium | This repository could not be built from a clean clone | Fixed |
| N-04 | Info | `StakingToken` can be minted by anyone | Documented |

### N-01. The first to stake takes everything that was waiting

ETH that arrives with nobody staking waited in `undistributed`, and the next stake received all of it. With 10 ETH waiting, a wallet that staked 1 token and claimed right away took the 10 ETH. MARKET is given away in an airdrop, so it cost nothing. It could happen at launch and any other time that everybody had left.

The first report accepted this and asked the owner to stake first. That depends on nobody being faster.

### N-02. A payment can be sandwiched in one block

Whoever staked just before a payment shared it in full, and could claim and ask for the tokens back in the same block. With 100 tokens staked for 60 days by one user, another that staked 9,900 just before a payment of 10 ETH took 9.9 ETH.

Launch fees were the easiest target: they pile up in the LaunchPad and arrive all together, in a transaction of the owner that anyone can see coming. A large sale had the same problem.

### The fix for both: rewards are paid over time

All the ETH that arrives is shared out second by second over 7 days (`REWARDS_DURATION`), among those staking at each moment. To earn from a payment one has to stay while it is paid.

- With nobody staking the clock stops. Nothing is lost, and the first to stake only earns alone until others join.
- A payment that arrives while another is being paid is added to it, and the time left becomes the average of the two, weighted by amount. Restarting the 7 days each time, as is common, would let anyone delay the rewards by sending 1 wei over and over.
- The check that refused stakes while the marketplace could not pay (`FeesNotCollected`) is no longer needed. Staking from inside a sale takes nothing, and a marketplace that fails no longer stops new stakes.

### N-03. This repository could not be built from a clean clone

`lib/` pointed to two submodules, but there was no `.gitmodules` saying where they are. The formatting check of the CI also failed. Both are fixed, and the compiler version is now fixed too.

### N-04. `StakingToken` can be minted by anyone

It is meant for tests, and now says so. With real rewards, whoever minted the most would take them all. Hypermarket stakes MARKET, whose supply is fixed.

## Findings of the first report

All of them are fixed in this repository, each with a test that carries its name.

| | Finding | Fix |
|---|---|---|
| S-01 | A stake that leaves keeps taking its share | `requestWithdraw` lowers `totalStaked` |
| S-02 | The fees of the marketplace cannot arrive | `collectFees()` pulls them, also on every stake, unstake and claim. `receive()` accepts ETH from anyone |
| S-03 | With nobody staking, rewards are rejected | They wait, with the clock stopped |
| S-04 | The owner can trap every stake | The wait is between 1 and 30 days, and changes only affect new requests |
| S-05 | A new request locks tokens that had finished waiting | Those are sent first |
| S-06 | Token transfers are not checked | `SafeERC20` |
| S-07 | Staking right before a payout takes most of it | Rewards are paid over time (N-02) |
| S-08 | Unused state, silent changes, one-step ownership | Removed, events added, `Ownable2Step` |

## What stays as it is

- **Fees nobody has collected yet are shared with newcomers.** The 7 days start when the fees reach this contract, not when the sale happens. Every stake, unstake and claim collects, and anyone can call `collectFees()`. If there is little activity, call it often.
- **A large stake takes a large part while it stays.** That is how staking works. It no longer works without staying.
- **Launch fees need the owner.** `LaunchPad.withdrawFees` only obeys its owner, who has to send them here.
- **The marketplace cannot be changed.** `core` and `bids` are fixed at deployment. With a new marketplace, deploy a new staking contract. The tokens and the rewards of the old one can still be taken out.
- **The owner can raise the minimum stake** without limit, which stops new stakes. It cannot touch those already made, nor the rewards.
- **Unstaking more starts the wait again** for the tokens that were still waiting.
- **A contract that cannot receive ETH cannot claim.** It can still take its tokens out.
- **The staking token must be a plain ERC-20**, without transfer fees or rebasing.

## How it was checked

- **Tests:** 35, with one or more per finding. Every line and branch of the contracts is covered.
- **Properties:** they hold after any mix of operations, with a marketplace that sometimes fails (1,500 runs of 150 calls). The tokens held are exactly those staked or waiting. The ETH held always covers what is owed, and all the ETH that came in is either held or claimed.
- **Any amounts:** three tests with 20,000 random cases each. `claimRewards` pays what `claimable` says, or up to a rounding leftover more (under 0.00000000001 ETH).
- **Faults on purpose:** 20 errors were introduced in the contract one at a time, and the tests caught 19. The other removes the reentrancy lock of `claimRewards`, which is a second protection: the rewards are set to zero before paying.
- **Slither 102 detectors:** nothing to fix. It points at the call to the marketplace before the state changes. Every function that moves a stake or pays is locked against reentrancy, and `receive()` has to run during that call to take in the fees.
- **The real marketplace:** with this contract in place of the current one in nft-marketplace, `DeployStaking` works unchanged, and the fees of a sale, an accepted bid and a launch reached two stakers in proportion. They also arrive with the marketplace paused. The other 372 tests of its suite pass. `test/Staking.t.sol` was left out: it expects payments to be handed out at once.

It has not been deployed to any network.
