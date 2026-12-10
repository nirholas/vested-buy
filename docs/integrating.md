# Integrating VestedBuy

## From Solidity

```solidity
import {VestedBuyHook} from "vested-buy/src/hooks/VestedBuyHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

PoolKey memory key = PoolKey({
    currency0: currencyA,          // must sort below currency1
    currency1: currencyB,
    fee: 3000,
    tickSpacing: 60,
    hooks: IHooks(address(hook))
});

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

// A buyer swaps exact-input in the buy direction, naming who the vesting belongs to:
//   swap(key, true, -1e18, abi.encode(beneficiary));
// and the grant holder later calls:
hook.claim(key, recipient);
```

## From TypeScript

`@hookforge/sdk` is not published to npm. Build it from a clone of [HookForge](https://github.com/nirholas/hookforge) (`npm run build -w @hookforge/registry -w @hookforge/sdk`).

```ts
import {getHook, hookAddress, poolKeyFor, poolId} from "@hookforge/sdk";

const hook = getHook("vested-buy");
const address = hookAddress("vested-buy", 8453);              // Base
const key = poolKeyFor({
  hook: address,
  currencyA: USDC,
  currencyB: WETH,
  tickSpacing: 60,
});
console.log(poolId(key));
```

## Identifying the hook from an address

Any caller holding only a hook address can find out what it is, without a registry:

```solidity
IHookMetadata(hookAddress).hookName();   // "VestedBuy"
IHookMetadata(hookAddress).specURI();    // points at hook.json
```

The permission bits are in the address itself, so a caller can also decode what the hook participates in with no call at all:

```ts
import {permissionsOf} from "@hookforge/sdk";
permissionsOf(address);
```

## Things that will bite you

- **Configure before you initialize.** The parameters are fixed for the pool's lifetime, and a pool the hook was never configured for cannot be created at all.
- **Anyone can configure a key that has no pool yet.** If someone front-runs your configuration with terms you did not want, pick a different `tickSpacing` and configure that instead. It is a different pool id and it costs them their gas.
- **`hookData` is optional.** Exactly 32 bytes is read as the beneficiary's address. Anything else, including empty, names nobody and the grant goes to the swap's `sender`, which is the router. A router that strips it can still trade the pool.
- **Buys must be exact-input.** An exact-output buy while vesting is live reverts with `ExactOutputBuysRefused()`, so an aggregator that routes exact-output cannot buy here until `endsAt`.
- **Every buy restarts the clock on the buyer's whole grant**, tokens that had already unlocked and not been claimed included, and a buy can name any account, so a stranger's sliver can restart someone else's clock. Claim before buying again.
- **`claim` cannot run inside a `PoolManager` unlock.** It opens its own to pay out and reverts with `AlreadyUnlocked()` if one is already open. Call it from an ordinary transaction.
- **Configure and initialize in one transaction.** Until the pool exists anyone can call `configure` for its key and the last call wins.
- **Deterministic addresses are not deployments.** An address published before a deploy is where the hook *will* be. There is no code at it until the deploy runs.

More at https://vested-buy.pages.dev.
