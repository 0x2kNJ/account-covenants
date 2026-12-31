# CovenantAccount

A minimal ERC-1967 account that implements [`IAccountCovenants`](src/IAccountCovenants.sol) for two profiles. It does not use LeanAccount.

| Profile | Committed | Beneficiary receives |
| --- | --- | --- |
| Native payment | ETH equal to the outstanding amount | ETH |
| Vault collateral | A quantity of ERC-4626 shares | The vault's underlying asset, by redemption |

## Rules

- **Generic calls and ERC-1271 signatures** work only while no right is open. This is the largest cost to the holder: swaps, votes, orders and logins wait until every right has closed. Otherwise the signer uses typed actions for payments, deposits and withdrawals, each with its own check.
- **Proxy.** The account claims support and grants rights only behind a proxy whose code hash is on a list fixed when the implementation is deployed. The plain ERC-1967 proxy of the same build is always on it. The deployer can add others, and has to confirm that none of them lets anyone change the implementation, or act as the account, except through the account's own code. A proxy with an administrator does not qualify. An EIP-7702 delegation is refused even if listed. The delegation drafted in EIP-7851 (`0xef0101 || address`) is not on the list, so nothing is granted there either. Do not list its hash. If the account was converted from a key, that key can still sign token permits. If it delegates straight to this code, `migrate` changes only the ERC-1967 slot. The account then refuses every action, and no key can repair it. Behind an unlisted ERC-1967 proxy the account works as a wallet without rights: it can pay, make calls and migrate, so nobody is locked out. A host that does not keep the implementation in the ERC-1967 slot, such as a minimal clone or a beacon proxy, cannot be initialized.
- **Adoption.** An existing account behind a listed proxy moves to this code by its ordinary upgrade, with `initialize` in the same transaction. Until a signer is set, anyone can set one. It has no rights until it grants one. What it ran before still needs review. The storage location is the one used by the first published version (`981f83c`), not an ERC-7201 location, so an account that ran that version keeps its signer, limits and records. An open right needs its beneficiary's consent to the move, as for any successor.
- **Priority.** Rights over the same vault may overlap. A later right reaches only shares above every earlier open pledge, even if it names another address for the same shares. Collecting on it reads the balance of every earlier vault, so a faulty earlier vault can block it. Check those vaults before accepting a later right. Redeemed shares are deducted from the pledge they came from.
- **Migration.** Every open beneficiary must have accepted the exact implementation and code hash in [`SuccessorConsents`](src/SuccessorConsents.sol), a separate contract. An EIP-7702 delegated account is refused while a right is open, even with consent. So is a successor that keeps a list of proxies without this account's proxy on it. With no right open the controller may choose either. Setup data is not supported.
- **IDs.** `SuccessorConsents` also numbers the rights of each account. Code that erases the account's storage cannot make an ID repeat, and one call can skip at most 2^64 IDs, so they cannot run out. Consent ends when the right closes. Accounts and their successors should share one deployment of it. Moving to code that uses another deployment, after other code has erased the storage, could repeat an ID.
- **Settlement.** Anyone can pay the outstanding amount. That closes the right and lifts its restriction on migration, provided the beneficiary can receive the payment.
- **Handover.** The incoming controller accepts a digest of the open rights. A right opened or changed in between makes acceptance fail. A settlement of 1 wei is enough to cause that, so the incoming controller may have to try again.
- **ETH.** Token actions may not lower the ETH reserve either, since some chains give the native coin an ERC-20 address. The account checks when the token call returns, because it runs no code during the call. Until then it refuses every other action, and `exercisable` returns zero.
- **Earlier code.** Reserves are computed from the listed rights. A record that is not listed cannot be used. The beneficiary still has to review what the account ran before, because token approvals survive.
- **Duration.** The signer sets a maximum. A longer right needs a separate transaction first.

## Proxy code hashes

`acceptsProxy(hash)` answers whether an implementation lists a proxy. A hash covers the compiler's metadata, so each build of the same source has its own. These two can be reproduced from this repository. Both are `ERC1967Proxy` from OpenZeppelin 5.5.0, whose only function forwards every call to the implementation.

| Build | Code hash |
| --- | --- |
| `reference/`, solc 0.8.33, optimizer 200, via IR, Cancun. Always listed by this implementation | `0x5d78a5ebbaa00bc9cb1651fdd1d7d4e0d234b7e4b7337a27afbfd27979b2a752` |
| LeanAccount factory at the pinned commits, solc 0.8.33, optimizer 1000000, via IR, Cancun | `0x7148c2e37dbd1f3f6cc5be01c623fab789f1edef9fd0c9441ffe09d603dc006e` |

Before funding an account, check that `acceptsProxy` returns true for its code hash:

```sh
cast call <account> 'acceptsProxy(bytes32)(bool)' $(cast codehash <account>)
```

If it returns false, the account works but cannot grant a right.

To list a proxy, read its verified source, confirm that nothing but the account's own code can change its implementation or act through it, and take the hash of a deployed instance:

```sh
cast codehash <proxy>
```

The hash covers the whole runtime code, including the metadata the compiler appends. The same source gives another hash with another compiler version, optimizer setting or source path, even one directory deeper. Each such build has to be listed on its own.

## Escrow comparison

`test_comparison_escrowSufficesForTransferableShares` shows a plain escrow protecting a lender while transferable shares keep earning. `test_comparison_escrowCannotTakeBoundShares` shows the case where it cannot: shares that only their original holder can redeem. An escrow could hold such a position only by opening it.

## Tests

```sh
forge test
python3 test/break_rules.py
MAINNET_RPC=<url> forge test --match-contract ForkTest -vv
```

The optional fork test pledges shares of a deployed yield-bearing vault, sDAI. It advances time by 180 days, withdraws yield, confirms the pledge cannot be withdrawn and lets the lender collect. It passed on 22 December 2026. The time change is simulated.

[`Specification.t.sol`](test/Specification.t.sol) covers IDs, events, the reserve during a call and random sequences that include code changes. [`Delegation7702.t.sol`](test/Delegation7702.t.sol) and [`ProxyAdministrator.t.sol`](test/ProxyAdministrator.t.sol) cover accounts that the specification excludes.

Tests named `test_limitation_` record known problems: an approval given before the pledge, by the signer or by the proxy's constructor, still moves the shares, a beneficiary can refuse settlement, a small settlement delays a handover, a vault that stops answering blocks every right ranked behind it, a vault that changes its asset changes what pays the right, and a successor can forward to an account whose own code changes later. A later vault is never called, so it cannot block an earlier right. A payer who approves the account for more than the debt leaves the rest to its controller. Accepting control covers the open rights and not the free assets, which the outgoing controller can still move.

## Limits

One signer, a contract or a key, calls the account directly. ERC-1271 signatures are accepted only from a signer that is a key. No ERC-4337 or EIP-8141 transport, no recovery, no guardian. Not for a chain with a transaction type that sends an account's ETH without running its code. The account cannot detect one. At most 16 open rights. Vaults with asynchronous redemption, rebasing shares or transfer fees are not supported. A beneficiary who never responds can block a migration until settlement or expiry.
