# Account Covenants

[![test](https://github.com/0x2kNJ/account-covenants/actions/workflows/test.yml/badge.svg)](https://github.com/0x2kNJ/account-covenants/actions/workflows/test.yml)

A proposed Ethereum standard for financial rights that an account grants to third parties and cannot discharge alone. The rights stay enforceable when the account's controller, signing keys or wallet code change.

Status: pre-ERC draft with reference implementations. The code has not been audited.

## What a covenant does

Authorization decides who can act for an account. A covenant gives someone else a right over assets the account keeps. The holder can use those assets within the agreed limits, and the beneficiary can exercise the right without the holder's approval.

An account that supports covenants:

- lists its open rights and what is committed to each;
- refuses actions that would remove committed assets;
- lets the beneficiary collect, and lets anyone pay the obligation in full;
- keeps every open right when control, keys or code change;
- refuses new code that its succession policy does not accept, and leaves key rotation available.

Support is optional. Once no right is open, ordinary migration resumes.

```mermaid
flowchart LR
    H[Account holder] -->|grants| R(Open right)
    R -->|beneficiary collects| X[Exercised]
    R -->|anyone pays| S[Settled]
    R -->|beneficiary gives up| L[Released]
    R -->|time runs out| E[Expired]
    C[New owner or new key] -->|right stays open| R
    W[New wallet code] -->|only if the succession policy accepts it| R
```

## Documents

- [Specification](covenants/specification.md)
- [Interface](reference/src/IAccountCovenants.sol)
- [Related work](covenants/prior-art.md)
- [Proposal overview](https://app.notion.com/p/Enforceable-commitments-in-programmable-Ethereum-accounts-43df8234d93b81b9b958eda7185ae515)
- [ETH payment demo](https://pq-account-commitments.vercel.app/), a browser simulation of V5

## Implementations

| | What it shows |
| --- | --- |
| [`reference/`](reference/README.md) | A minimal account with two kinds of right behind one interface: a funded ETH payment, and collateral over ERC-4626 shares that stay in the account. |
| [`leanaccount-v5/`](leanaccount-v5/README.md) | An earlier ETH payment prototype on pinned commits of two LeanAccount drafts, over ERC-4337, with a post-quantum signer test. It has its own interface and does not claim support for the one specified here. |

Before relying on a right, a beneficiary should review the account's current code, everything it ran before the grant and every successor it can move to. The [specification](covenants/specification.md#what-a-beneficiary-has-to-verify) lists what to check.

## Run the tests

Requires Git, [Foundry](https://getfoundry.sh) and Python 3.12 or later. Results below used Foundry 1.8.3 and solc 0.8.33.

```sh
git clone https://github.com/0x2kNJ/account-covenants.git
cd account-covenants
git submodule update --init
```

Reference account:

```sh
cd reference
forge test
python3 test/break_rules.py
```

V5, from the repository root. The first run downloads the pinned LeanAccount commits:

```sh
python3 leanaccount-v5/run.py --full
python3 leanaccount-v5/run.py --full --init-data
python3 leanaccount-v5/check_abi.py
python3 leanaccount-v5/break_rules.py
```

| Suite | Result |
| --- | --- |
| Reference account, 31 December 2026 | 98 tests and 5 invariants passed. Each of 109 rules was removed in turn, and a test failed each time. |
| V5 on LeanAccount #24, with a local migration hook, 30 December 2026 | 220 passed, 34 of them V5 tests |
| V5 on LeanAccount #25, 30 December 2026 | 228 passed, 34 of them V5 tests |

The suites include attacks found during review. They are not a security audit.

## Scope

- A collateral right commits a quantity of shares. It does not protect their value or guarantee that a vault allows withdrawals.
- While any right is open, the reference account allows only actions it can check. Generic calls and ERC-1271 signatures, including swaps, votes and logins, resume once every right has closed.
- Token approvals given before a grant, by the signer, earlier code or the proxy's constructor, can still move pledged tokens. The account cannot list them. Check them before accepting a right.
- The account's code holds the covenant, so nothing may act for the account without running that code. This excludes an EIP-7702 account, whose original key still works, and a proxy with its own administrator. Each implementation grants only behind proxies that its deployer has reviewed and listed, and never for an EIP-7702 account.
- A key that can no longer send transactions can still sign a token permit. The [specification](covenants/specification.md#eligibility) states when an account under another form of delegation, such as the one drafted in EIP-7851, qualifies.
- V5 covers native ETH, without a duration limit or settlement. It is not PACE compliant.

## Contributing

The most useful contributions are an implementation in another wallet, a kind of right that this lifecycle cannot express, and an attack on either implementation. Please open an issue.

## Upstream discussion

LeanAccount is maintained separately, and this repository is not part of it.

- [Commitments and account migration, issue #4](https://github.com/kassandraoftroy/lean-account/issues/4#issuecomment-7919688745)
- [Proposed migration policy hook, PR #25](https://github.com/kassandraoftroy/lean-account/pull/25), closed on 24 December 2026 without being merged. V5 is tested on its commit `6c262deb`.

## License

The code is under the [MIT license](LICENSE). The specification is released under [CC0](https://creativecommons.org/publicdomain/zero/1.0/), as the ERC process requires. V5 builds against LeanAccount, also MIT, which the test runner downloads at pinned commits. See [NOTICE](NOTICE).
