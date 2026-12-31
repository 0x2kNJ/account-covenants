# Account covenants and related work

This compares account covenants with proposals and contracts that reserve assets, or restrict an account, for a third party. Statuses are as of 22 December 2026, except where a row gives a later date. The comparison is based on specifications and source code. OneBalance resource locks and Rhinestone's account locker hook are not included.

I am an author of ERC-8312.

## Where each approach fits

| Situation | Existing designs | Account covenants |
| --- | --- | --- |
| Funded ETH payment | An immutable escrow reserves the funds and lets the beneficiary collect alone | The ETH stays in the account and appears with its other obligations |
| Right over a transferable yield-bearing token | An escrow holds the token while it keeps earning. ERC-7246 works where the token implements it | The token stays in the account, whether or not its contract supports encumbrance |
| Several ranked rights over one position | A purpose-built escrow for each arrangement | Ranking is part of the profile |
| A position the account cannot transfer | An escrow has to open and hold it from the start | The account pledges the position it already holds |
| One view of an account's open rights | Separate records in each contract | `openCovenants` |
| Migration or a new controller while rights are open | Left to each account | Defined by the continuity rules |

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
| [LeanAccount #25](https://github.com/kassandraoftroy/lean-account/pull/25) | Proposed an optional migration policy hook that receives the destination. Closed on 24 December 2026 without being merged. [#24](https://github.com/kassandraoftroy/lean-account/pull/24), at the commit used here, has no hook. |
| [Default account system contract](https://github.com/ethereum/EIPs/pull/12993), open | Replaces [forshtat/EIPs #11](https://github.com/forshtat/EIPs/pull/11), which #25 assumed and which closed on 22 December 2026. |
| [EIP-7702](https://eips.ethereum.org/EIPS/eip-7702), Final | The original key can still move ETH or change the delegation. Such an account cannot offer the guarantee. |
| [EIP-7851](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-7851.md), Draft | Lets the account's code disable that key for transactions and delegation changes, so that only the code can change the delegation. Tokens that verify ECDSA signatures themselves can still accept a permit from the key. An account whose initcode installs this delegation has no such key. |
| [EIP-8141](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-8141.md), Draft | Frames can send value from the account without its execution code. Backing has to be checked during validation. |
| [EIP-8130](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-8130.md), Draft | Its account lock freezes keys, the opposite of keeping rotation available. An [open update](https://github.com/ethereum/EIPs/pull/12462) removes the lock. |
| [ERC-4337](https://eips.ethereum.org/EIPS/eip-4337), Final | Missing prefunds leave the account during validation. |
| [ERC-7579](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-7579.md) and [ERC-6900](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-6900.md), Draft | Modules can enforce a rule. ERC-7579 lists a module that reverts on uninstall as a risk to the account, so persistence needs explicit support. |
| [ERC-7710](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-7710.md) and [ERC-7715](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-7715.md), Draft | Define delegated authority and permission requests. They reserve nothing for a third party. |
| [ERC-8312](https://github.com/ethereum/ERCs/pull/1833) and [ERC-8427](https://github.com/ethereum/ERCs/pull/2037), open | Bound what a delegate may do or spend. Neither reserves funds for a separate beneficiary. |
| [ERC-8403](https://github.com/ethereum/ERCs/pull/1979), Draft, and [ERC-7947](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-7947.md), Draft | Cover authority changes and recovery. Neither says what happens to third-party rights. |
| [ERC-6551](https://github.com/ethereum/ERCs/blob/master/ERCS/erc-6551.md), Review | Discusses locking an account to stop it being emptied before a sale, a related problem for incoming controllers. |
