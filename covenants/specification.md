---
title: Account Covenants
description: Third-party rights over account assets that survive changes of control, keys and wallet code
author: Matthias Hauser (@0x2kNJ)
discussions-to: https://ethereum-magicians.org/t/pre-erc-account-covenants-that-survive-key-and-wallet-changes/30899
status: Draft
type: Standards Track
category: ERC
created: 2026-12-22
requires: 165, 1271, 4626, 7702
---

> Pre-ERC draft.

## Abstract

An account covenant is a right that an account grants to a third party and cannot discharge alone. This document defines a lifecycle for such rights: creation, discovery, allocation of assets, enforcement, exercise, continuity and discharge. Profiles define the economic terms. Two are described here, a funded ETH payment and collateral over vault shares that stay in the account.

## Motivation

A counterparty may rely on a financial right long after the mandate of the agent or signer that granted it. Today such rights usually require moving the asset into a contract that enforces them. That separates the asset from the account, and it is unavailable for positions that cannot be transferred.

A programmable account can enforce a right over assets it keeps. The account holder can continue to use them within the agreed limits. This creates problems of its own. A counterparty needs to find the right, see what backs it and exercise it without the account holder. An incoming controller or wallet needs to know what is already owed. Replacing the account's code must not remove the enforcement.

## Specification

The key words "MUST", "MUST NOT", "SHOULD", "SHOULD NOT" and "MAY" in this document are to be interpreted as described in RFC 2119 and RFC 8174. They apply to accounts claiming support and, where a sentence names the beneficiary, to the beneficiary of a right.

### Terms

- **Right**: terms accepted by the account in favour of a beneficiary. It is open until it is exercised, settled, released or expired.
- **Controller**: whoever the account's code currently allows to authorize actions. It can be a contract.
- **Original key**: the ECDSA key from which the account's address is derived, if there is one. An address derived from a deployment has none.
- **Profile**: the economic rules for one kind of right, identified by a `bytes32` value.
- **Enforcement code**: all code whose replacement could change whether an open right is honoured. It includes the account implementation and any module or external contract the right depends on.
- **Succession policy**: the rule that decides which enforcement code may replace the current code while a right is open.

### Eligibility

A covenant is held by the account's code, with any module or contract that code relies on. An account qualifies only if nobody can act for it without running that code.

An account claims support by returning true from ERC-165 `supportsInterface` for the identifier of `IAccountCovenants`, defined below. The claim is not evidence of enforcement.

An account MUST NOT claim support while any authority, other than a token approval given before the grant, can move committed assets or replace enforcement code without that code running. This excludes:

- an EIP-7702 account whose original key can still send transactions or change the delegation;
- an account whose original key can still authorize a transfer of committed assets by a signature that the token checks without calling the account, such as an [ERC-2612](https://eips.ethereum.org/EIPS/eip-2612) permit;
- a transaction type that sends ETH from the account without running its code, unless validation rejects such calls while a right is open;
- an administrator who can upgrade a proxy or disable a module outside the succession policy.

An account whose own code is an [EIP-7702](https://eips.ethereum.org/EIPS/eip-7702) delegation indicator (`0xef0100 || address`) MUST return false from `supportsInterface` for `IAccountCovenants` and MUST NOT grant a right. Its original key can send transactions and change the delegation at any time.

An account whose own code is any other delegation indicator MUST return false from `supportsInterface` for `IAccountCovenants` and MUST NOT grant a right, unless it can establish all of the following:

- no original key can send transactions, change the delegation or authorize a transfer of assets that are committed or that the grant would commit;
- no code that runs as the account can change the delegation outside the succession policy;
- the account refuses a grant in any transaction in which its own code has recorded a change of the delegation.

This document requires no particular structure. An immutable account, a proxy, a module and a delegated account that meets the conditions above can all comply. Where other code surrounds the enforcement code, such as the proxy in front of an implementation or the account that installs a module, the account MUST NOT claim support or grant a right unless that surrounding code can neither move committed assets nor replace the enforcement code outside the succession policy. An account behind a proxy can establish this by checking its own code hash against a list of reviewed proxies that nobody can change. An existing account behind a listed proxy can then adopt covenants by an ordinary upgrade.

An account cannot detect a transaction type that sends its ETH without running its code, or an approval given before the grant. Whoever deploys the account has to rule out the first on that chain. The beneficiary has to check both before accepting a right.

Enforcement MAY sit in the account, a module or an external contract. Support covers only rights granted after opt-in. Adoption creates no rights.

### Interface

An account claiming support MUST implement this interface.

```solidity
/// @notice Lifecycle shared by different covenant profiles.
/// @dev These functions report and operate on rights. They do not prove that the account enforces them.
interface IAccountCovenants {
    enum Status {
        Missing,
        Open,
        Exercised,
        Settled,
        Released,
        Expired
    }

    struct Covenant {
        address beneficiary;
        bytes32 profile;
        uint48 from;
        uint48 until;
        Status status;
        uint256 outstanding;
        bytes terms;
    }

    event CovenantOpened(
        uint256 indexed id,
        address indexed beneficiary,
        bytes32 indexed profile,
        uint256 amount,
        uint48 from,
        uint48 until,
        bytes terms
    );
    event CovenantReduced(uint256 indexed id, uint256 outstanding);
    event CovenantClosed(uint256 indexed id, Status status);

    function lastCovenantId() external view returns (uint256);
    function openCovenants() external view returns (uint256[] memory);
    function covenant(uint256 id) external view returns (Covenant memory);

    /// @notice Amount the beneficiary could collect now, before any limit of an external protocol.
    function exercisable(uint256 id) external view returns (uint256);

    /// @notice Beneficiary only, within the window. Pays the smaller of `amount` and the outstanding amount.
    function exercise(uint256 id, uint256 amount) external returns (uint256 paid);

    /// @notice Anyone may pay the beneficiary from their own funds, up to the outstanding amount.
    function settle(uint256 id, uint256 amount) external payable returns (uint256 paid);

    /// @notice Beneficiary only.
    function release(uint256 id) external;

    /// @notice Anyone, at or after the end.
    function expire(uint256 id) external;

    /// @notice Whether the account's succession policy accepts this implementation now.
    function acceptsSuccessor(address implementation) external view returns (bool);
}
```

### Lifecycle

1. **Creation.** The account chooses how a grant is authorized. IDs start at 1 and increase, possibly with gaps. An account MUST take them from a counter outside its own storage that no code running in the account can lower, and MUST continue above the highest ID it has recorded itself. An ID therefore never repeats while the account's code uses the same counter, even if other code erased the storage in between. Code that uses a different counter after such an erasure could repeat one, so a beneficiary reviews the counter with the code. A right MUST have a beneficiary other than the account, a nonzero amount, and an end later than both its start and the current time. The account MUST emit `CovenantOpened` with the complete terms. It SHOULD let the controller limit the duration of new rights, and SHOULD require separate permission before a delegate can grant one. This document sets no universal maximum duration.
2. **Discovery.** `openCovenants()` MUST list every open right. `covenant(id)` MUST return the terms, status and outstanding amount of any right issued while the account supports this interface. Other code that the account runs once no right is open could erase a closed record. Its events remain. An account MUST NOT honour or report as open a right that `openCovenants()` omits.
3. **Allocation.** Each profile MUST say what is committed, whether that is a quantity or a value, and how rights over the same asset rank. A new right MUST NOT reduce or block what an earlier open right can reach.
4. **Enforcement.** While a right is open, every account action MUST leave the committed assets in place when it ends. This includes fees, prefunds, delegated execution, batches, callbacks, token approvals given while the right is open, and ERC-1271 signatures. The account MUST reject an action it cannot check.
5. **Exercise.** Only the beneficiary MAY call `exercise(id, amount)`, when `from <= block.timestamp < until`. It pays the smaller of `amount` and the outstanding amount, so a payment made by someone else just before does not make the call fail. The account MUST deliver that sum or revert. Repeated exercise MUST NOT take more than was committed. When the committed assets are used up, the right closes even if the outstanding amount is not zero. No controller authorization is required.
6. **Discharge.** Anyone MAY call `settle(id, amount)` to pay the beneficiary from their own funds, up to the outstanding amount. The account MUST deliver the sum paid or revert. Only the beneficiary MAY call `release(id)`. Anyone MAY call `expire(id)` at or after the end. A right past its end stays committed until it is closed. Reducing the outstanding amount MUST emit `CovenantReduced`. Closing a right MUST emit `CovenantClosed` once. A closed right cannot reopen.

Amendment is not supported. A beneficiary releases a right and the account grants another.

### Continuity

1. An open right MUST keep its beneficiary and terms. A change of controller, signer, delegation, module or implementation MUST NOT discharge or amend it.
2. The succession policy MUST be determined no later than the grant. While a right is open, the policy MUST NOT be loosened without the consent of every affected beneficiary.
3. While a right is open, the account MUST reject every replacement of enforcement code that the policy does not accept, whoever authorizes it. This covers recovery, combined key and code updates, and destination initialization. While a right is open, the account also MUST reject a successor whose code is an EIP-7702 delegation indicator, and `acceptsSuccessor` MUST return false for it. A beneficiary's consent does not lift this. The account SHOULD also reject a successor that reports it would not support the account as it stands, for example because it does not list the account's proxy.
4. Key rotation MUST NOT require a migration or a beneficiary's consent. It remains subject to the account's own authorization rules.
5. Once no right is open, these rules MUST NOT restrict migration.

A policy can name successors in advance, or accept an implementation once every open beneficiary consents to it. `acceptsSuccessor` reports the account's own answer. How a beneficiary learns the policy or records consent is outside the interface. Consent SHOULD NOT be kept in account storage, because code that ran before the grant could have written it. Consent SHOULD identify one grant by something the account cannot reset. Otherwise code that restarts the IDs could make an earlier consent apply to a new right. Consent SHOULD end when the right closes, so that other code cannot list the closed right again and rely on it. The reference account keeps both consent and the ID counter in a separate [contract](../reference/src/SuccessorConsents.sol).

### Profile: funded ETH payment

Identifier: `keccak256("AccountCovenants.NativePayment")`.

The committed asset is `amount` wei held by the account. Terms are empty. The account MUST refuse a grant exceeding its uncommitted ETH, and MUST NOT send ETH that would take its balance below the sum of outstanding amounts. A token call MUST revert if it lowers the account's ETH below that sum, since on some chains the native coin also has an ERC-20 address. The account runs no code while the token does, so it checks when the call returns. Until then it MUST refuse every other action, including exercise. The full amount is available to the beneficiary throughout the window.

### Profile: vault collateral

Identifier: `keccak256("AccountCovenants.VaultCollateral")`.

The committed asset is a number of ERC-4626 shares held by the account. Terms are `abi.encode(address vault, uint256 shares)`. The outstanding amount is in the vault's underlying asset. The asset is not part of the terms. It is read from the vault at each exercise and settlement, so the beneficiary has to check that the vault cannot change it.

- The account MUST hold the shares at the grant and MUST NOT let the controller reduce its balance below the largest remaining pledge on that vault, through any contract address.
- Rights over one vault MAY overlap. A lower ID ranks first. A later right MUST NOT reach shares pledged to an earlier open right, including through another contract address.
- Exercise redeems shares and pays the underlying asset to the beneficiary. Shares redeemed are deducted from the pledge.
- The profile commits a quantity of shares. It does not guarantee their value, or that the vault will allow withdrawals.
- Yield on pledged shares stays with them. The controller MAY withdraw shares above the pledge at their current value.

### What a beneficiary has to verify

An account can return any value from this interface. A matching ABI or a stored record is not evidence of enforcement.

| Question | What the interface gives | What else is needed |
| --- | --- | --- |
| Was the right recorded? | `covenant(id)`, `CovenantOpened` | Confirmation of the emitting account |
| Is it backed now? | `exercisable(id)` | The account's actual balance, every earlier right it ranks behind and, for tokens, approvals given before the grant |
| Can ETH leave without the account's code? | Nothing | Review of the chain's transaction types |
| Does the current code enforce it? | Nothing | Review of the running code, its proxy or delegation, and its dependencies |
| Can an original key act without that code? | Nothing | How the address was created. If a key exists, what the protocol and the token still accept from it |
| Did earlier code prepare a way around it? | Nothing | Review of every implementation the account has run |
| Will successor code enforce it? | `acceptsSuccessor` | Review of the succession policy and every successor it accepts |
| Can the asset fail? | Nothing | Review of the token or vault, including pauses, upgrades and losses |

The question about earlier code matters because an account can run other code before a grant, write storage or give approvals, and then return to reviewed code. Upgrade events are complete only up to the first implementation that was not reviewed, since that code could have changed the account without an event. An account created on reviewed code that has never left it avoids the question.

A beneficiary SHOULD NOT give value in the transaction that grants the right. Some account code changes take effect only when a frame or transaction ends, and the account cannot see one that earlier code has prepared. The beneficiary SHOULD check the account's code and implementation again after that transaction.

## Rationale

**Compared with an escrow.** An immutable escrow gives a beneficiary the same protection for a funded ETH payment, and it does not restrict wallet migration. The same holds for a single right over transferable vault shares, which keep earning inside an escrow. The reference tests include that comparison.

**What the account adds.** An account can pledge a position that its token rules do not let it transfer. An escrow could hold such a position only if it had opened it, and been admitted to it, from the start. The account also keeps one list of what it owes across different kinds of right, which an incoming controller can inspect and accept. Several beneficiaries can rank over one position without a separate contract for each combination.

**Delegated accounts.** [EIP-7851](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-7851.md), a draft, adds a second delegation indicator, `0xef0101 || address`. The protocol then rejects transactions and delegation changes signed by the original key, and only code that runs as the account can change the delegation, with the instruction `SETSELFDELEGATE`. At the protocol level the account is then held by its code.

The conditions on the original key go further than EIP-7851 does, for the reason given under "Original keys" in Security Considerations. The same EIP lets initcode install the indicator, and an account created that way has no original key. An account converted from a key qualifies only for assets that no signature of that key can move.

`SETSELFDELEGATE` takes effect when the transaction, or the top-level frame of a frame transaction, ends, and no instruction reveals a pending change. An account can refuse a grant after its own code has recorded one. It cannot see one that earlier code recorded in the same transaction, so the beneficiary has to look again afterwards.

The Specification states these conditions without the indicator's value or the instruction. A change to the draft would alter how an account meets them and not what they require. Accounts behind proxies do not depend on it.

**Common lifecycle, separate economics.** Payment and collateral share creation, listing, exercise, discharge and continuity. They differ in what is committed and what is guaranteed, so those rules belong to profiles.

**Settlement.** Without `settle`, a paid lender could keep blocking a migration until expiry. It gives the controller an exit that preserves the beneficiary's economic right, as long as the beneficiary can receive the payment.

**Small rights.** A right of 1 wei restricts migration as much as a large one. That follows from protecting every right equally. Duration limits, settlement and successor consent reduce the effect on the account holder.

## Backwards Compatibility

Existing accounts are unaffected unless they opt in. An account core has to leave four decisions to the wallet: refusing a migration, a generic call, an ERC-1271 signature and a prefund.

[LeanAccount #25](https://github.com/kassandraoftroy/lean-account/pull/25) proposed an optional hook for the first. It was closed on 24 December 2026 without being merged. V5 runs on its commit `6c262deb`.

The current [PACE draft](https://github.com/ethlabs-org/portable-account-core-interface/blob/main/ERC.md) does not say whether a wallet may add conditions to `migrate`. It says that "the binding puts no condition on what the action calls" and that an admin may make key and code changes. Read broadly, that could exclude any further condition. Read as a rule about authorization, it leaves room for an authorized action to revert during execution. The `migrate` procedure lists its own revert conditions and is silent on others. Its authors would need to clarify this.

A separate PACE rule is explicit. An ERC-4337 operation on its shared nonce key is valid if and only if an admin signed it. A wallet following both documents over ERC-4337 would have to enforce covenants during execution. Where a transaction type makes calls as the account without running its code, enforcement during execution is not available.

ERC-7579 and ERC-6900 define module interfaces. Neither guarantees that a module stays installed while a third party relies on it.

## Reference Implementation

| | [CovenantAccount](../reference/README.md) | [V5](../leanaccount-v5/README.md) |
| --- | --- | --- |
| Account | Minimal ERC-1967 account, behind listed proxies | LeanAccount #24 and #25, at pinned commits |
| Profiles | ETH payment, vault collateral | ETH payment |
| Interface | `IAccountCovenants` | An earlier ETH-specific ABI, without settlement |
| Claims support as defined here | Yes | No |
| Succession policy | Consent of every open beneficiary | One mutually reviewed peer wallet |
| Transport | Direct calls from the signer | ERC-4337 |

V5 predates this interface, and the requirements above do not describe it. Together they show that two profiles can share a lifecycle and that two account designs can keep a right across changes of control, keys and code.

## Security Considerations

**Original keys.** While the original key can send transactions or change the delegation, it can send the committed ETH or replace the code. Neither runs the account's code, so the account cannot refuse. EIP-7851 ends both powers and leaves a third. A token whose `permit` or signed transfer accepts an `ecrecover` signature from the account's address also accepts one from the retired key, and pledged shares then leave without a call to the account. Reserved ETH is exposed in the same way where the native coin has such a token address. The reference test `test_7702_keyMovesSharesByPermit` shows the transfer from an account under an EIP-7702 delegation, which rejects the same signature itself. The token makes the same check whichever indicator the account holds.

Two things remove this path. A token can check whether the owner has code and, if so, ask the account through ERC-1271, which the account refuses while a right is open. A chain can restrict `ecrecover`: under [EIP-8151](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-8151.md), a draft, the precompile returns nothing for an address whose code is neither empty nor an EIP-7702 delegation indicator, which includes an account under EIP-7851. Where [EIP-8565](https://github.com/ethereum/EIPs/blob/master/EIPS/eip-8565.md) is also active, the account can vouch for a signature, and has to refuse that too while a right is open. A token that recovers signatures in its own code is not covered by that rule. An account without an original key is not exposed. The reference account grants only behind listed proxies, which are deployed contracts.

**Code the account can replace itself.** Where an account can change its own delegation or implementation, a single path in its code that reaches the change without the succession policy can end every right. A `DELEGATECALL` to an address chosen by the controller is such a path. The reference account delegates calls only to its implementation, which changes only in `migrate`.

**Lock-in.** A phished signature or a delegate allowed to grant rights can restrict migration for the full duration. Wallets need a clear warning before consent.

**Faulty enforcement code.** A narrow succession policy can trap an account on code with a known bug. Letting the controller broaden it alone would defeat the right. Consent requires beneficiaries to respond. Settlement helps only an account holder who can pay.

**Earlier code.** Tests found that code used before the grant could write a hidden right or a consent into storage and use it later to take the backing. The reference account now counts and honours only listed rights, refuses to grant over a malformed list, and keeps consent outside the account. V5 refuses IDs outside the current period and checks its total before each further grant. Token approvals given by earlier code remain a risk in any account.

**Earlier approvals.** A token approval given before the grant, by a constructor, earlier code or the signer, still moves pledged tokens, and also reserved ETH where the native coin has an ERC-20 address. The account cannot list its approvals, so the beneficiary has to check them before accepting a right. Reference tests demonstrate the loss of pledged shares.

**Signatures.** A token permit that accepts ERC-1271 can move pledged tokens without an account call. The reference account refuses all signatures while a right is open, which also blocks logins, orders and Permit2.

**Generic calls.** The reference account refuses them while any right is open, since it cannot check their effect. Swaps, votes and most other protocol calls then need a typed action. An implementation can use narrower checks if they cover every path to the pledged assets.

**Fees.** ERC-4337 collects missing prefunds during validation. EIP-8141 fees and value transfers need an equivalent check. V5 rejects operations needing a prefund and refuses native frame approval.

**Payers.** Anyone may settle a right. If the account collects a token payment through an allowance, its controller could spend what is left over once generic calls are available again. A payer should approve the exact amount in the same transaction.

**Handover.** Accepting an account's open rights says nothing about its other assets. The outgoing controller can move them until the handover completes, so an incoming controller should check balances in the same transaction.

**External protocols.** A vault can lose value, pause, change its code or limit withdrawals. The account cannot prevent this. Exercise must not call a contract named only by a later right, or the controller could add one that fails and block an earlier beneficiary. In the reference account a failing earlier vault still blocks later rights, so their beneficiaries should review every vault ranked ahead.

**Code identity.** A code hash identifies runtime code. It does not describe dependencies, storage or initialization behaviour. It is checked when the account migrates and not afterwards. The key of an EIP-7702 delegated account can change its code later, so such an account is refused as a successor while a right is open. A successor that is a proxy, that holds another kind of delegation indicator, or that delegates calls to an address which it can change or whose own code can change, passes the same check and has to be reviewed with its dependencies. Whoever deploys an implementation with a list of proxies has to confirm that no listed proxy lets anyone change the implementation, or act as the account, except through the account's own code. The beneficiary reviews the proxy of its own account in the same way. The hash of an account's own proxy says nothing about what its constructor or earlier implementations did to storage and approvals.

**Beneficiaries.** A contract that cannot receive the payment can be neither paid nor settled, so its right restricts migration until it is released or expires. Public events reveal the terms.

## Copyright

Copyright and related rights waived via [CC0](https://creativecommons.org/publicdomain/zero/1.0/).
