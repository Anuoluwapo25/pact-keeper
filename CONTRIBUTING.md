# Contributing to Pact

This repository holds Pact's contracts (a Uniswap v4 hook, its vaults and their managers) and its web app. The code is unaudited and runs on testnet only.

## Setup

- [Foundry](https://getfoundry.sh/) v1.10.0, the version the CI workflow pins. Install it with `foundryup -i v1.10.0`. This also puts the `solar` compiler on your `PATH`, which the `ci` profile needs.
- Node.js 22, the version the CI workflow pins, for the web app.
- The libraries in `lib/` are git submodules:

```bash
git submodule update --init --recursive
```

## Build and test the contracts

```bash
forge build
forge test
FOUNDRY_PROFILE=ci forge test
```

Run the suite under both profiles before you open a pull request.

- **Default profile** (`forge test`): solc 0.8.26 with the optimizer on (200 runs). This is the compiler the contracts are deployed with, and every size and gas figure in the docs comes from it. Output goes to `out/`.
- **`ci` profile** (`FOUNDRY_PROFILE=ci forge test`): the same suite compiled with [Solar](https://github.com/paradigmxyz/solar). Two independent compilers agreeing on the whole suite is a stronger check than one. Solar's code generation is experimental, so this profile is for testing only. Never deploy with it. Output goes to `out-solar/` and `cache-solar/`. If forge stops with `` `solc` "solar" does not exist ``, `solar` is not on your `PATH`.

The CI workflow in `.github/workflows/test.yml` is set up to run the suite under both profiles and to lint and build the web app.

### Contract size

Every contract must stay under the 24 KB limit (24,576 bytes of runtime code), measured with the default profile. `forge build --sizes` lists every contract except `PactVaultDeployer`, the library that holds the vault's creation code and the largest Pact artifact. Check it on its own; this prints its size in bytes:

```bash
forge inspect PactVaultDeployer deployedBytecode | awk '{print (length($0) - 2) / 2}'
```

## Tests read the clock through cheatcodes

In `test/`, read the time with `vm.getBlockTimestamp()` and the block number with `vm.getBlockNumber()`. Never use `block.timestamp` or `block.number`.

The reason: a compiler may treat `block.timestamp` and `block.number` as constant for the whole call, which they are on a real chain. In a test, `vm.warp` and `vm.roll` change them in the middle of the test's own call, so an optimizing compiler can reuse a value read before the warp or the roll. Solar does this, and forge-std's `Vm.sol` says the same in the comments on `getBlockTimestamp()` and `getBlockNumber()`. The test then warps to the wrong time or checks against a stale value. `vm.getBlockTimestamp()` and `vm.getBlockNumber()` always return the current value.

This must print nothing:

```bash
grep -rnE 'block\.(timestamp|number)' test/
```

## Formatting

- Don't run `forge fmt` over the whole repository. It rewrites code nobody changed and buries your change in the diff.
- Match the style of the code around your change.
- Keep new and changed Solidity lines to 120 characters, the `forge fmt` default.

## Web app

`web/` is a React and viem app. Run these from `web/`:

```bash
npm ci          # install exactly what package-lock.json lists
npm run lint    # ESLint: must report no errors
npm run build   # type-check (tsc -b), then the production build (vite build)
```

`npm run sync` rewrites the two files in `web/src/generated/`: the contract ABIs, copied from `out/`, and the deployed addresses, read from `broadcast/DeployPact.s.sol/<chainId>/run-latest.json`. Run it after `forge build` with the default profile whenever a contract's ABI changes, and after a deployment. Commit what it writes. Never edit `web/src/generated/` by hand.

`web/README.md` explains how to run the app locally and which chain it reads.

## Local demo

`script/local-demo.sh` plays the demo story on a local anvil chain: traders generate fees, the price leaves every range, curators react in each management mode, a neglectful curator is slashed, another takes the free seat, fees are collected and seat tax is paid. It needs anvil running, a deployment made with `DEMO_CURATOR_KEYS` (so the four demo vaults exist), and `npm run sync` after that deployment. The exact commands are in the script's header. It uses only anvil's public test keys.

Run it after a change to the contracts or to the scripts in `script/`. It is the quickest way to see the whole flow still work end to end.

## Pull requests

A pull request must contain:

- What changes and why, and the issue it closes if there is one.
- Tests. A bug fix comes with a test that fails without the fix. A new rule comes with a test for each way to break it.
- Both test profiles passing, and every contract under 24 KB if `src/` changed.
- If `web/` changed: `npm run lint` and `npm run build` passing.
- If an ABI changed: the output of `npm run sync`, with `script/` and `web/` updated to match.
- If behaviour changed: README.md, ARCHITECTURE.md and the NatSpec in `src/` updated to say what the code now does.
- No softened limitations. The README's Known limitations section changes only when the code it describes changes, and the pull request names the test that shows it.
- No unrelated reformatting.

The pull request template has a checklist for these.

## Where the mechanism is documented

- [README.md](README.md): what Pact does, the contracts, the hook's permissions and the [Known limitations](README.md#known-limitations).
- [ARCHITECTURE.md](ARCHITECTURE.md): the design of each contract, the call flows, the trust model and the security notes.
- The NatSpec comments in `src/`: the rules, next to the code that enforces them.
- `test/`: one suite per part of the mechanism. The file names say which.

## Questions and security reports

Ask about the mechanism with a "Mechanism question" issue, and report bugs with a "Bug report" issue. Never report a vulnerability in a public issue: follow [SECURITY.md](SECURITY.md).

Everyone taking part follows the [code of conduct](CODE_OF_CONDUCT.md).
