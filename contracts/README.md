# Pactolus contracts

Solidity 0.8.28, Foundry, `via_ir`, EVM `cancun`, on Elysium (chain 99901).

## Live: V9

**The source of the live vaults is not in this folder.** It is on the branch [`v9-fixes`](https://github.com/pactolusfi-Ely/pactolus/tree/v9-fixes), commit `8757a47`, and its [README](https://github.com/pactolusfi-Ely/pactolus/blob/v9-fixes/README.md) describes the design, the roles and the known limits.

Zero Cool audited the V9 vault contracts in December 2026 and reviewed our fixes: [all findings and our comments](https://pactolus.fun/audit). Addresses are in the [main README](../README.md#contracts-elysium-chain-99901) and the [docs](https://pactolus.fun/docs).

## In this folder

None of these files were part of the V9 audit, except that `PactolusSplit.sol` and `PactolusBase.sol` also have a version on `v9-fixes`, which was.

| File | What it is | State |
|---|---|---|
| `src/PactolusStaking.sol` | $PCTLS staking. No owner, no pause, no upgrade. Rewards are paid out over 7 days | Live |
| `src/dip/PactolusRangeOrders.sol` | Range Orders, see its [README](src/dip/README.md) | Live, launch caps |
| `src/PactolusVaultV7.sol`, `PactolusVaultV8.sol` with their factories and exits | Vaults before V9 | Replaced by V9, withdrawals open |
| Everything older (V1 to V6) | First versions | Replaced |
| `src/lib/`, `src/interfaces/` | Maths and interfaces from Uniswap v4, imports adjusted | |

The V1 and V4 descriptions that used to be here are in the git history of this file.

## Tests

```bash
forge install foundry-rs/forge-std --no-git
forge test -vv    # forks Elysium mainnet
```
