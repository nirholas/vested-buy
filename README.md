# VestedBuy

VestedBuy is a Uniswap v4 hook that vests part of what a buyer receives from a pool: the buyer keeps `immediateBps` of each buy at once, and the hook holds the rest and releases it linearly after a cliff, to be claimed as real tokens. The vesting lives in the pool, not the token, so the token stays a plain ERC-20 and every other venue trades it normally. Unaudited. No owner, and the hook keeps nothing for itself: everything it withholds is the buyer's.

- **Site:** https://vested-buy.pages.dev
- **Catalogue:** https://hookforge.pages.dev
- **Contract:** [`src/hooks/VestedBuyHook.sol`](src/hooks/VestedBuyHook.sol)
- **Licence:** Apache-2.0

## What it does

| | |
| --- | --- |
| What is vested | Each exact-input swap in the configured buy direction, while `block.timestamp < endsAt`. The buyer keeps `immediateBps / 10000` of the output (after the pool's LP fee) and the hook withholds the rest. Sells, and swaps after `endsAt`, are ordinary. |
| Schedule | Nothing unlocks for `cliff` seconds after the account's latest buy. Then the grant unlocks linearly over `duration` seconds (`duration` 0 unlocks it all at the cliff). One grant per account per pool. |
| Callbacks | `afterInitialize`, `afterSwap`, `afterSwapReturnsDelta` (3 of 14). Mask `0x1044`. |
| Fee | None for the hook. The pool's LP fee is whatever its key says and is not changed. |
| Where the funds sit | In the hook, as ERC-6909 claims on the `PoolManager`. `claim` burns the claim and sends the real token. The hook holds no tokens directly. |
| Whose grant | `hookData` of exactly 32 bytes is read as the beneficiary address. Any other `hookData` names nobody and the grant goes to the swap's `sender`, usually a router. |
| Pools served | Any number. Each pool key is configured before it is initialized, and a pool that was never configured cannot be initialized with this hook. |
| Admin | None. No owner, pause, upgrade path, clawback or way to change a pool's terms once it exists. |

## How it works

A token that wants its early buyers to hold has two options today and both are bad. Vesting in the token contract binds everyone forever, including the market makers and the exchanges the project needs, and it is the reason so many tokens ship with transfer restrictions nobody can later remove. Or the project vests nothing and watches the first hour decide the price, because a buyer who can sell immediately is not a holder, they are a position with a very short horizon.

The thing that actually wants vesting is not the token, it is the purchase. Buying through this pool during its vesting period delivers a share of the tokens now and the rest on a schedule, and the token itself is untouched: no transfer hooks, no allowlist, no permanent restriction, and every other venue trades it normally. A project can point its launch at this pool, get holders rather than flippers out of it, and still have a plain ERC-20.

After a buy, the hook reads the swap's output, leaves the buyer `immediateBps` of it and takes the rest as ERC-6909 claims on the `PoolManager`, returned as a positive hook delta, which is how v4 says "the swapper receives this much less". The withheld amount is added to the beneficiary's grant and the grant's clock is set to the time of the buy. `claim(key, to)` pays whatever has unlocked, as real tokens, to any address the grant holder chooses.

Exact-output buys are refused while vesting is live (`ExactOutputBuysRefused()`). Uniswap v4 lets a hook adjust only the swap's unspecified currency, which on an exact-output buy is the input, not the output. A hook that quietly declined to vest those would be a hook whose vesting is bypassed by changing one field, so it says no instead.

## Prior art

Vesting is normally a property of the token (transfer restrictions, locked allocations) or of a distribution contract that holds an allocation and releases it. Vesting the purchase at the venue, so the token stays a plain ERC-20 and only buys through this pool are vested, is the contribution here.

## Where it does not help

It shapes a launch, it does not enforce a lockup. Only buys through this pool are vested, so the same token bought on any other venue is not, and a project that needs that should vest in the token. The schedule cannot be cancelled or clawed back by anybody, including the project, which is deliberate but means a buyer who loses their key loses the unvested remainder.

A grant has one schedule and every buy restarts its clock, so topping up relocks tokens that had already unlocked and not yet been claimed. Claim before buying again. Because a buy can name any account, a stranger can do the same to someone else: buying a sliver and naming them restarts that account's clock on its whole grant, and repeating it before the cliff ends keeps the unvested part from ever unlocking. A test (`test_anyoneCanRestartAnotherAccountsScheduleByNamingThem`) pins this. The cost to the attacker is a sliver of tokens and gas, and the sliver is added to the victim's grant.

## Using it

Uniswap v4 removed `hookData` from `initialize`, so per-pool terms arrive out of band: call `configure` for a pool key whose pool does not exist yet, then initialize it. The terms are fixed from then on, but anyone can call `configure` on a key with no pool until it is initialized (the last call wins), so do both in one transaction.

```solidity
hook.configure(
    key,
    VestedBuyHook.Config({
        buyIsZeroForOne: true,                    // buying currency1 means selling currency0
        immediateBps: 2_000,                      // the buyer keeps 20% now, 80% vests
        cliff: 7 days,                            // seconds after the latest buy before anything unlocks
        duration: 30 days,                        // seconds over which the rest unlocks, after the cliff
        endsAt: uint64(block.timestamp + 90 days) // unix time after which buys are no longer vested
    })
);

poolManager.initialize(key, startingSqrtPriceX96);
```

A buyer swaps exact-input in the buy direction. To vest to a specific account, pass its address as `hookData`:

```solidity
swap(key, /* zeroForOne */ true, /* amountSpecified */ -1e18, abi.encode(beneficiary));

hook.claimable(poolId, beneficiary);   // unlocked and not yet claimed
hook.claim(key, recipient);            // called by the grant holder, pays real tokens to `recipient`
```

### Parameters

| Parameter | Type | Units | Limits |
| --- | --- | --- | --- |
| `buyIsZeroForOne` | `bool` | `true` if buying currency1 (selling currency0) | |
| `immediateBps` | `uint16` | basis points (`10000` = 100%) | At most `10000`, else `InvalidShare()`. `10000` vests nothing. |
| `cliff` | `uint32` | seconds | Counted from the account's latest buy. |
| `duration` | `uint32` | seconds | Counted from the end of the cliff. `0` unlocks everything at the cliff. |
| `endsAt` | `uint64` | unix timestamp, seconds | Must be in the future, else `EndsInThePast()`. |

## What it does not do

- It does not restrict the token. What the buyer receives immediately is freely transferable, and the token has no hooks, allowlist or lock.
- It does not vest sells, exact-output sells, or any buy after `endsAt`. An exact-output buy while vesting is live reverts.
- It does not keep a schedule per buy. There is one grant per account per pool, and every buy restarts the clock on all of it.
- It does not check who a buy is attributed to. Anyone can name anyone, which gives the named account the tokens and restarts its clock.
- It does not let anyone cancel a grant, recover it, or change a pool's terms after initialization. The project cannot either.
- It does not pay a claim from inside a `PoolManager` unlock. `claim` opens its own unlock to pay out, so a router that calls it mid-unlock reverts with `AlreadyUnlocked()`. Call it from an ordinary transaction.
- It does not protect a pool's terms before initialization. Until the pool exists, anyone can replace them.
- It does not take a fee for the hook, the deployer or the project.

## What it reverts with

| Error | Meaning |
| --- | --- |
| `EndsInThePast()` | A vesting period that has already ended cannot be configured. |
| `ExactOutputBuysRefused()` | Exact-output buys cannot be vested, so they are refused while vesting is live. See the contract notes. |
| `InvalidShare()` | `immediateBps` above 100% would deliver more than the buy produced. |
| `NothingVested()` | There is nothing unlocked to claim. |
| `PayoutNotPoolManager()` | Only the `PoolManager` may drive the callback. Named distinctly because `BaseHook` declares its own. |
| `PoolAlreadyInitialized()` | The pool already exists, so its configuration is final. |
| `PoolNotConfigured()` | The pool was initialized without a configuration for this hook. |

## The callbacks it claims

Uniswap v4 reads a hook's permissions from the low fourteen bits of its own address, which is why deploying one means mining a CREATE2 salt. This hook claims 3 of the fourteen:

- `afterInitialize`
- `afterSwap`
- `afterSwapReturnsDelta`

Mask: `0x1044`, so every deployment of this hook has an address ending in those bits.

## It says what it is, on-chain

Every hook in this family implements `IHookMetadata`: four view functions that let an indexer, a wallet, a router or an agent identify a hook from its address alone, with no registry in the loop.

```bash
cast call $HOOK "hookName()(string)"    # VestedBuy
cast call $HOOK "hookVersion()(string)" # 1.0.0
cast call $HOOK "specURI()(string)"     # the machine-readable manifest
cast call $HOOK "hookTags()(string[])"  # launch, vesting, anti-flip, time, no-admin
```

The manifest this repository ships as [`hook.json`](hook.json) is what `specURI()` points at.

## Build and test

```bash
git clone --recurse-submodules https://github.com/nirholas/vested-buy
cd vested-buy
forge build
forge test
```

Foundry (the tests here run on 1.10.1), Solidity 0.8.26, EVM version `cancun` (Uniswap v4 requires transient storage).

## Deploy

```bash
# Dry run: mines the salt and prints the address without sending anything.
forge script script/Deploy.s.sol --rpc-url $RPC_URL

# For real.
forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify
```

Needs `PRIVATE_KEY` in the environment and a funded deployer on the target chain. See [`docs/deploying.md`](docs/deploying.md).

## Status

**Unaudited.** It is built on OpenZeppelin's `BaseHook` and tested against a real `PoolManager` (27 Foundry tests, one of them fuzzed). No third party has reviewed it, and this repository records no deployments. Read "where it does not help" and "what it does not do" above before putting money behind it. Not affiliated with Uniswap Labs.

## FAQ

### What is VestedBuy?

A Uniswap v4 hook that vests part of what a buyer receives from a pool. The buyer keeps a configured share of each buy immediately, and the hook holds the rest and unlocks it linearly after a cliff, so a launch can sell to holders instead of same-block exits.

### How can it vest a purchase without changing the token?

The hook acts on the swap, not on the ERC-20. In `afterSwap` it takes part of the buyer's output as ERC-6909 claims on the `PoolManager` and returns a positive hook delta, so the swapper receives less. The token has no transfer hook, allowlist or lock, and other venues trade it normally. The tradeoff is that only buys through this pool are vested.

### What does a buyer get, and when?

With `immediateBps` 2000, `cliff` 7 days and `duration` 30 days, a buy that outputs 1000 tokens pays 200 at once and withholds 800. Nothing of the 800 unlocks for 7 days after the buy, then it unlocks linearly and is fully unlocked 37 days after the buy. The amounts are rounded down.

### How do I claim?

The grant holder calls `claim(key, to)`, which pays everything that has unlocked, as real tokens, to `to`. `claimable(poolId, account)` shows the amount first. It reverts with `NothingVested()` when there is nothing unlocked, and it cannot be called from inside a `PoolManager` unlock.

### Can I vest a buy to a different address?

Yes. Pass the address as `abi.encode(beneficiary)` in `hookData`. Any other `hookData`, including an empty one, names nobody and the grant goes to the swap's `sender`, which is usually a router. There is no signature, so anyone can name anyone: that gives the named account the tokens and restarts its clock.

### What happens if I buy again before the first buy has unlocked?

There is one grant per account per pool, so the new buy restarts the clock on the whole grant, including tokens that had already unlocked and not been claimed. Claim first, then buy.

### Why does my swap revert with ExactOutputBuysRefused?

An exact-output buy cannot be vested, because v4 lets a hook adjust only the swap's unspecified currency, which there is the input. Swap exact-input instead. Exact-output swaps are accepted again once `endsAt` has passed, and exact-output sells are never affected.

### Can the project change the terms, cancel a grant or recover tokens?

No. There is no owner. Terms are fixed once the pool is initialized, and nothing can cancel, claw back or reassign a grant, so a buyer who loses their key loses the unvested remainder.

### Is it audited, deployed, and how do I deploy it?

It is unaudited and `hook.json` lists no deployed addresses. The constructor takes only the `PoolManager`, so the script needs just `PRIVATE_KEY`: `forge script script/Deploy.s.sol --rpc-url $RPC_URL` is a dry run and `--broadcast --verify` sends it. The script finds the `PoolManager` from the chain id (`src/libraries/Chains.sol`) and mines a CREATE2 salt so the address ends in `0x1044`. Then call `configure` for each pool before initializing it.

<!-- three.ws:growth -->
## More from the same author

- [All repositories by nirholas](https://github.com/nirholas/nirholas#readme): the full catalog, grouped by topic
- [three.ws](https://three.ws): the platform for 3D AI agents with Solana wallets, a skill marketplace and x402 payments
- Questions or ideas: [open an issue](https://github.com/nirholas/vested-buy/issues) or [start a discussion](https://github.com/nirholas/vested-buy/discussions)

<!-- /three.ws:growth -->

<!-- nirholas:watermark -->

---

<p align="center">
  Built by <a href="https://github.com/nirholas"><b>nirholas</b></a> · <a href="https://x.com/nichxbt">@nichxbt</a> · <a href="https://github.com/nirholas">github.com/nirholas</a>
</p>

<!-- /nirholas:watermark -->
