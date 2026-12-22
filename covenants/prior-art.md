# Account covenants and related work

Review date 22 December 2026. Statuses were read from the ethereum/ERCs and ethereum/EIPs repositories on that date. I searched proposals, open and closed pull requests, and Ethereum Magicians. I found no proposal for an account-level covenant or native ETH reservation. That is the result of a search and does not establish novelty.

I am an author of ERC-8312.

## Finding

Existing designs already cover part of the objective.

| Situation | Is an existing design enough? |
| --- | --- |
| Funded ETH payment | Yes. An immutable escrow reserves the funds and lets the beneficiary collect alone. |
| One right over a transferable yield-bearing token | Usually. An escrow holds the token while it keeps earning. ERC-7246 also works where the token implements it. |
| Several ranked rights over that token | Possible with a purpose-built escrow. Each arrangement needs its own design. |
| A position the account holds and cannot transfer | Not by moving it. An escrow would have to open and hold the position from the start. |
| One view of everything an account owes, across kinds of right | No common interface found. |
| What a wallet migration or new controller must do with open rights | No rule found in the account proposals below. |

The case for a common lifecycle rests on the last three rows. Two reference implementations by one author support it. Independent implementations do not exist yet.

## Closest designs

"Outside the account" means a wallet change cannot alter the enforcing state.

| Work | Enforced by | Beneficiary collects alone | Funds reserved | After a key, controller or wallet change | Several rights |
| --- | --- | --- | --- | --- | --- |
| [ERC-7246](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-7246.md), Review | Token contract | Yes, with `transferFrom` | Yes | Unaffected, outside the account | Yes, summed per taker, no time window |
| [ERC-1996](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-1996.md), Stagnant | Token contract | Only if also the notary | Yes | Unaffected, outside the account | Yes, by ID |
| Immutable ETH escrow | Escrow contract | Yes, if designed so | Yes | Unaffected, outside the account | Yes |
| [The Compact](https://github.com/Uniswap/the-compact) | Singleton with allocator and arbiter | Through an arbiter | Depends on the allocator and reset period | Unaffected, outside the account | Yes |
| [Etherspot CredibleAccountModule](https://github.com/etherspot/etherspot-modular-accounts/blob/master/src/modules/validators/CredibleAccountModule.sol) | ERC-7579 validator and hook | Through a session key | ERC-20 only. An admin role can disable a session | Reverts its own uninstall while a live session is unclaimed. Replacing the account code is outside the module's control | Yes |
| V5 in this repository | Account code | Yes | Native ETH | Preserved between two reviewed wallets. Other migrations refused | Yes |
| CovenantAccount in this repository | Account code | Yes | Native ETH, or a quantity of vault shares without a value guarantee | Preserved in wallets every open beneficiary accepts | Yes, ranked over one position |

Etherspot's module is the closest in architecture. It checks locked balances after calls. It shows that wallets already restrict account-held assets for third parties, and that enforcement in a module depends on the account around it.

## Account and authority proposals

| Work | Relevance |
| --- | --- |
| [PACE draft](https://github.com/ethlabs-org/portable-account-core-interface/blob/main/ERC.md) | Standardizes keys and `migrate`. It has no check for open rights. It says an authorization binding puts no condition on what an action calls, and does not say whether a wallet may add conditions to `migrate`. V5 also restricts ERC-4337 validation, which its shared nonce key does not allow, so V5 is not PACE compliant. |
| [LeanAccount #25](https://github.com/kassandraoftroy/lean-account/pull/25) | Adds an optional migration policy hook that receives the destination. [#24](https://github.com/kassandraoftroy/lean-account/pull/24) has no hook. Both are open drafts. |
| [Default account system contract](https://github.com/ethereum/EIPs/pull/12993), open | Replaces [forshtat/EIPs #11](https://github.com/forshtat/EIPs/pull/11), which #25 assumes and which closed on 22 December 2026. |
| [EIP-7702](https://eips.ethereum.org/EIPS/eip-7702), Final | The original key can still move ETH or change the delegation. Such an account cannot offer the guarantee. |
| [EIP-7851](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-7851.md), Draft | Would let an EOA give up that key, which removes this obstacle. |
| [EIP-8141](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-8141.md), Draft | Frames can send value from the account without its execution code. Backing has to be checked during validation. |
| [EIP-8130](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-8130.md), Draft | Its account lock freezes keys, the opposite of keeping rotation available. An [open update](https://github.com/ethereum/EIPs/pull/12462) removes the lock. |
| [ERC-4337](https://eips.ethereum.org/EIPS/eip-4337), Final | Missing prefunds leave the account during validation. |
| [ERC-7579](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-7579.md) and [ERC-6900](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-6900.md), Draft | Modules can enforce a rule. ERC-7579 lists a module that reverts on uninstall as a risk to the account, so persistence needs explicit support. |
| [ERC-7710](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-7710.md) and [ERC-7715](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-7715.md), Draft | Define delegated authority and permission requests. They reserve nothing for a third party. |
| [ERC-8312](https://github.com/ethereum/ERCs/pull/1833) and [ERC-8427](https://github.com/ethereum/ERCs/pull/2037), open | Bound what a delegate may do or spend. Neither reserves funds for a separate beneficiary. |
| [ERC-8403](https://github.com/ethereum/ERCs/pull/1979), Draft, and [ERC-7947](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-7947.md), Draft | Cover authority changes and recovery. Neither says what happens to third-party rights. |
| [ERC-6551](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-6551.md), Review | Discusses locking an account to stop it being emptied before a sale, a related problem for incoming controllers. |

## Options compared

| Option | Assessment |
| --- | --- |
| General lifecycle with separate profiles | Preferred. Payment and collateral share it in one reference account. More kinds of right and a second author are needed to confirm it. |
| ETH payment ERC alone | Weak. It competes with escrow and token encumbrance. |
| Migration rule alone | Useful for account cores. It leaves discovery, allocation, exercise and discharge undefined. |
| Existing contracts, no new ERC | Enough for the first two situations above. |

## What would strengthen the case

1. A second wallet, by another author, using the same lifecycle.
2. A third kind of right that fits it without changing the interface.
3. A deployed non-transferable position where a lender would accept this protection.
4. An answer from the PACE authors on whether a wallet may add conditions to `migrate`.

## Not verified

OneBalance resource locks and Rhinestone's account locker hook were not reviewed at source level. The behaviour of the listed contracts was read and not executed.
