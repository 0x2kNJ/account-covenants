# LeanAccount prototype (V5): payment rights across migrations

V5 tests whether a wallet can preserve voluntary, fully funded ETH payment rights across a handover, credential rotation and an implementation change. It starts with a programmable proxy and no rights. Only grants made after opt-in count. Nothing is imported from an earlier account or from V4.

Alice grants Bob 3 ETH and Charlie 2 ETH from 10 ETH. David accepts control, rotates his key, moves to the approved batch wallet and spends the remaining 5 ETH. Bob collects independently. Charlie's 2 ETH still prevents departure to an incompatible wallet. When Charlie releases the right, David can move back and spend the remaining 2 ETH.

## What differs between runs

- [PR #24](https://github.com/kassandraoftroy/lean-account/pull/24) at `4b850eee` uses account-managed credentials. The runner adds a local copy of the hook declaration and call in the temporary build. The reviewed upstream revision lacks this hook.
- [PR #25](https://github.com/kassandraoftroy/lean-account/pull/25) at `6c262deb` uses a mock shared PACE keystore. The default run leaves the upstream core unchanged.
- Both use the same wallet and tests. The adapters differ only in how they read the active signer. The upstream fixture checks the resulting credential in each design.
- The default wallet verifies the destination and both runtime code hashes in the migration hook. It separately requires empty setup data while rights remain open. The optional local experiment passes setup data to the hook and moves that restriction into the hook. The experimental overload forwards to the original hook by default, so existing one-argument policies still run. It changes no upstream files in the checkout.

## Reproduce

Run from the repository root with Python 3.12+, Foundry and the initialized submodules pinned at the common base. The runner fetches the pinned upstream commits if they are missing. It builds in `cache/v5` and does not change the checkout.

```sh
git submodule update --init
python3 leanaccount-v5/run.py
python3 leanaccount-v5/run.py --init-data
python3 leanaccount-v5/run.py --full
python3 leanaccount-v5/run.py --full --init-data
python3 leanaccount-v5/check_abi.py
python3 leanaccount-v5/break_rules.py
python3 leanaccount-v5/run.py --pr 25 --match-test test_V5_Lifecycle -vv
```

Each run rebuilds disposable source directories under `cache/v5`. The two hook variants exercise the same tests. The setup test uses a harmless read-only call to show how one wallet can reject the same setup while rights are active and allow it after release. It does not imply that this particular call would harm a beneficiary.

## Local verification · 22 December 2026

Foundry 1.8.3, solc 0.8.33. All 23 V5 tests passed in each configuration, with 256 randomized backing amounts per run. Full suites include these same 23 tests and the upstream tests.

| Source | Destination-only hook | Experimental overload |
| --- | --- | --- |
| #24 with local hook | 209 passed | 209 passed |
| #25 | 217 passed | 217 passed |

No tests failed or were skipped in these four final runs. The #25 overload run includes the unmodified upstream migration policy fixture. Replacing the one-argument signature outright had failed to compile that fixture.

`break_rules.py` removes 15 wallet rules one at a time from the #25 build. At least one V5 test failed each time.

Review found that code used before V5 could leave a hidden right in storage and later use it to lower the reserve. V5 now accepts only IDs from the current period, which starts when the first right is granted with none open. Before each further grant it checks its recorded total against the open rights. That check reads every right granted in the period, so its cost grows with their number.

#25 has since moved to `075407dd`. With the destination-only hook, an earlier version of these files passed there, 215 tests in the full suite. The pins above stay in place for reproduction.

## Limits

Experimental, single signer, two trusted wallet implementations, proxy only. V5 sets no maximum duration, so a 1 wei right with a distant end blocks ordinary migration until its beneficiary releases it. There is no emergency upgrade path. V5 is not PACE compliant. It accepts only its own call format and no missing prefund during ERC-4337 validation, while the current PACE draft makes an operation on its shared nonce key valid if and only if an admin signed it. Whether that draft allows extra conditions on `migrate` is unclear. Requires separate EntryPoint funding. Uses ordinary ERC-4337 execution, disables native Frames approval and excludes validation-time migrations. The tests cover the wallet lifecycle in Foundry, including a post-quantum signer from the first grant. They do not establish production security, public bundler acceptance or compatibility with independently developed wallets. The [demo](https://pq-account-commitments.vercel.app/) simulates the payment lifecycle in the browser.
