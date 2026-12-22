# CovenantAccount

A minimal ERC-1967 account that implements [`IAccountCovenants`](src/IAccountCovenants.sol) for two profiles. It does not use LeanAccount.

| Profile | Committed | Beneficiary receives |
| --- | --- | --- |
| Native payment | ETH equal to the outstanding amount | ETH |
| Vault collateral | A quantity of ERC-4626 shares | The vault's underlying asset, by redemption |

## Rules

- **Generic calls and ERC-1271 signatures** work only while no right is open. This is the largest cost to the holder: swaps, votes, orders and logins wait until every right has closed. Otherwise the signer uses typed actions for payments, deposits and withdrawals, each with its own check.
- **Priority.** Rights over the same vault may overlap. A later right reaches only shares above every earlier open pledge, even if it names another address for the same shares. Collecting on it reads the balance of every earlier vault, so a faulty earlier vault can block it. Check those vaults before accepting a later right. Redeemed shares are deducted from the pledge they came from.
- **Migration.** Every open beneficiary must have accepted the exact implementation and code hash in [`SuccessorConsents`](src/SuccessorConsents.sol), a separate contract. Setup data is not supported.
- **Settlement.** Anyone can pay the outstanding amount. That closes the right and lifts its restriction on migration, provided the beneficiary can receive the payment.
- **Handover.** The incoming controller accepts a digest of the open rights. A right opened or changed in between makes acceptance fail. A settlement of 1 wei is enough to cause that, so the incoming controller may have to try again.
- **ETH.** Token actions may not lower the ETH reserve either, since some chains give the native coin an ERC-20 address.
- **Earlier code.** Reserves are computed from the listed rights. A record that is not listed cannot be used. The beneficiary still has to review what the account ran before, because token approvals survive.
- **Duration.** The signer sets a maximum. A longer right needs a separate transaction first.

## Escrow comparison

`test_comparison_escrowSufficesForTransferableShares` shows a plain escrow protecting a lender while transferable shares keep earning. `test_comparison_escrowCannotTakeBoundShares` shows the case where it cannot: shares that only their original holder can redeem. An escrow could hold such a position only by opening it.

## Tests

```sh
forge test
python3 test/break_rules.py
MAINNET_RPC=<url> forge test --match-contract ForkTest -vv
```

The optional fork test pledges shares of a deployed yield-bearing vault, sDAI. It advances time by 180 days, withdraws yield, confirms the pledge cannot be withdrawn and lets the lender collect. It passed on 22 December 2026. The time change is simulated.

Tests named `test_limitation_` record known problems: an approval given before the pledge still moves the shares, a beneficiary can refuse settlement, a small settlement delays a handover, and a vault that stops answering blocks every right ranked behind it. A later vault is never called, so it cannot block an earlier right. A payer who approves the account for more than the debt leaves the rest to its controller. Accepting control covers the open rights and not the free assets, which the outgoing controller can still move.

## Limits

Single ECDSA signer calling directly. No ERC-4337 or EIP-8141 transport, no recovery, no guardian. At most 16 open rights. Vaults with asynchronous redemption, rebasing shares or transfer fees are not supported. A beneficiary who never responds can block a migration until settlement or expiry. Not audited.
