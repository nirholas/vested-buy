# AGENTS.md

Operating notes for AI coding agents (Claude Code, Codex, Cursor, Copilot and others) working in this repository. Everything here is derived from the files actually in the tree, so trust it over guesses, and update it when the facts change.

## What this repository is

VestedBuy is a Uniswap v4 hook that vests part of what a buyer receives from a pool: the buyer keeps a set share at once and the rest unlocks linearly after a cliff, claimable as real tokens. The token stays a plain ERC-20. No owner. Unaudited.

- Homepage: https://vested-buy.pages.dev
- Source: https://github.com/nirholas/vested-buy
- Primary language: Solidity
- License: Apache License 2.0 (see the LICENSE file)

## Repository layout

- `src/hooks/VestedBuyHook.sol`: the hook. Extends OpenZeppelin's `BaseHook` (via `uniswap-hooks`), `src/base/ForgeMetadata.sol` (on-chain identity), `src/base/ForgePayout.sol` (pays a claim by opening a `PoolManager` unlock) and `src/base/PoolConfigurable.sol` (per-pool terms set before the pool exists).
- `src/interfaces/IHookMetadata.sol`: the on-chain identity interface. `src/libraries/Chains.sol`: PoolManager addresses by chain id.
- `test/VestedBuyHook.t.sol` (12 tests, one fuzzed) and `test/VestedBuyBehaviour.t.sol` (15 tests pinning who a buy vests to, what a top-up does, what can change before a pool exists, and what the hook holds). `test/utils/ForgeTest.sol` is the shared harness.
- `script/Deploy.s.sol`: mines the CREATE2 salt and deploys. The constructor takes only the `PoolManager`, so it needs only `PRIVATE_KEY`.
- `hook.json`: the manifest `specURI()` points at. `web/`: the static site (`web/src/`, `node web/build.mjs` writes the gitignored `web/dist/`). `docs/`: deploying and integrating notes.
- `lib/`: git submodules (`git clone --recurse-submodules`). Do not edit them.

## Setup

```bash
git clone --recurse-submodules https://github.com/nirholas/vested-buy
cd vested-buy
```

There is no npm install step. `package.json` only has script wrappers.

## Commands

| Task | Command |
|---|---|
| build contracts | `forge build` |
| test | `forge test` (tests here ran on Foundry 1.10.1, Solidity 0.8.26, EVM `cancun`) |
| build the site | `node web/build.mjs` |
| dry-run deploy | `forge script script/Deploy.s.sol --rpc-url $RPC_URL` |

## Rules specific to this repo

- The hook's flags are `afterInitialize | afterSwap | afterSwapReturnsDelta` (mask `0x1044`). Tests, the deploy script and the README must agree.
- `claim` pays through `ForgePayout`, which opens its own `PoolManager` unlock. It must be called from an ordinary transaction, never from inside an unlock, and a hook callback must never call it.
- One grant per account per pool, and every buy restarts its clock. A buy can name any account through `hookData`. Both are pinned by tests in `test/VestedBuyBehaviour.t.sol`; if you change them, change the README, `hook.json` and the site in the same commit.
- If the constructor ever gains arguments, `script/Deploy.s.sol` must pass them too, with a test in `test/DeployScript.t.sol` that proves it.
- Never write "deployed" or "production": `hook.json` lists no deployments and the hook is unaudited.

Run `forge test` before you consider a change finished. If a command fails on code you did not touch, say so in your report instead of silently skipping it.

## Conventions

- `.env` files are gitignored; never commit credentials, and read configuration from environment variables.
- Read the surrounding code before adding to it, and match its naming, file organisation and error-handling style.
- Keep `README.md` accurate: if a change alters behaviour, commands or configuration, update the docs in the same commit.
- Do not leave TODO comments, stub functions, placeholder data or commented-out code behind. Finish what you start or leave it out.
- Small, focused commits with a subject line that describes the change, not the act of committing.

## Where to raise things

- Bugs and feature requests: https://github.com/nirholas/vested-buy/issues
- Questions and ideas: https://github.com/nirholas/vested-buy/discussions
- Security issues: report privately at https://github.com/nirholas/vested-buy/security/advisories/new, never in a public issue.
