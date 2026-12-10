// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {VestedBuyHook} from "src/hooks/VestedBuyHook.sol";
import {PoolConfigurable} from "src/base/PoolConfigurable.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/// @dev Claims from inside a `PoolManager` unlock, the way a batching router would.
contract ClaimsInsideAnUnlock is IUnlockCallback {
    IPoolManager internal immutable manager;
    VestedBuyHook internal immutable hook;
    PoolKey internal key;

    constructor(IPoolManager _manager, VestedBuyHook _hook, PoolKey memory _key) {
        manager = _manager;
        hook = _hook;
        key = _key;
    }

    function run() external {
        manager.unlock("");
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        hook.claim(key, address(this));
        return "";
    }
}

/// @notice Pins what the hook does at the edges the main suite does not reach: who a buy vests to, what a top-up does
/// to the schedule, what can be changed before a pool exists, and what the hook holds.
contract VestedBuyBehaviourTest is ForgeTest {
    using CurrencyLibrary for Currency;

    VestedBuyHook internal hook;
    PoolKey internal poolKey;
    PoolId internal poolId;

    uint160 internal constant FLAGS =
        uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG);

    uint16 internal constant IMMEDIATE = 2_000;
    uint32 internal constant CLIFF = 7 days;
    uint32 internal constant DURATION = 30 days;
    uint64 internal endsAt;

    address internal victim = address(0xB0B);
    address internal friend = address(0xF00D);

    function setUp() public {
        setUpForge();
        vm.warp(1_800_000_000);
        endsAt = uint64(block.timestamp + 90 days);

        hook = VestedBuyHook(
            deployHookToNamespace("src/hooks/VestedBuyHook.sol:VestedBuyHook", FLAGS, abi.encode(address(manager)), 0x5B5B)
        );
        poolKey = _launch(60, true, IMMEDIATE, endsAt);
        poolId = poolKey.toId();
    }

    /// @dev Configures, initializes and seeds a pool on this hook. `tickSpacing` is what tells the pools apart.
    function _launch(int24 tickSpacing, bool buyIsZeroForOne, uint16 immediateBps, uint64 ends)
        internal
        returns (PoolKey memory key)
    {
        key = PoolKey(currency0, currency1, 3000, tickSpacing, IHooks(address(hook)));
        hook.configure(
            key,
            VestedBuyHook.Config({
                buyIsZeroForOne: buyIsZeroForOne,
                immediateBps: immediateBps,
                cliff: CLIFF,
                duration: DURATION,
                endsAt: ends
            })
        );
        manager.initialize(key, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams(-int24(tickSpacing) * 1000, int24(tickSpacing) * 1000, 1e19, bytes32(0)), ZERO_BYTES
        );
    }

    function _total(address account) internal view returns (uint256 total) {
        (uint128 t,,) = hook.grantOf(poolId, account);
        return t;
    }

    function test_aBuyThatNamesNobodyVestsToTheRouterThatMadeIt() public {
        swap(poolKey, true, -1e17, ZERO_BYTES);

        assertGt(_total(address(swapRouter)), 0, "the router holds the grant");
        assertEq(_total(address(this)), 0, "the account that called the router holds none");
    }

    function test_hookDataThatIsNotExactlyOneWordIsIgnored() public {
        // A 20-byte packed address is not a 32-byte word, so it names nobody and the router gets the grant.
        swap(poolKey, true, -1e17, abi.encodePacked(victim));

        assertEq(_total(victim), 0, "the packed address named nobody");
        assertGt(_total(address(swapRouter)), 0, "the router holds the grant");
    }

    function test_aTopUpRestartsTheClockOnTokensThatHadAlreadyUnlocked() public {
        swap(poolKey, true, -1e17, abi.encode(address(this)));
        vm.warp(block.timestamp + CLIFF + DURATION);
        uint256 firstTotal = _total(address(this));
        assertEq(hook.claimable(poolId, address(this)), firstTotal, "everything from the first buy is unlocked");

        swap(poolKey, true, -1e15, abi.encode(address(this)));

        assertEq(hook.claimable(poolId, address(this)), 0, "the unlocked tokens are locked again by the second buy");
        vm.warp(block.timestamp + CLIFF + DURATION);
        assertEq(hook.claimable(poolId, address(this)), _total(address(this)), "and unlock again after a full schedule");
    }

    function test_anyoneCanRestartAnotherAccountsScheduleByNamingThem() public {
        swap(poolKey, true, -1e17, abi.encode(victim));
        vm.warp(block.timestamp + CLIFF + DURATION);
        uint256 owed = hook.claimable(poolId, victim);
        assertGt(owed, 0, "the victim could claim everything");

        // A stranger buys a sliver and names the victim: nothing the victim signed, nothing the victim can refuse.
        swap(poolKey, true, -1e12, abi.encode(victim));

        assertEq(hook.claimable(poolId, victim), 0, "the victim's unlocked tokens are locked again");
        assertLt(_total(victim) - owed, owed / 1e3, "by a sliver worth less than a thousandth of the grant");
    }

    function test_aConfigurationCanBeReplacedUntilThePoolIsInitialized() public {
        PoolKey memory key = PoolKey(currency0, currency1, 3000, 30, IHooks(address(hook)));
        hook.configure(
            key,
            VestedBuyHook.Config({buyIsZeroForOne: true, immediateBps: 9_000, cliff: 0, duration: 0, endsAt: endsAt})
        );
        // Anyone can call `configure` for a key that has no pool yet, so the last call before `initialize` wins.
        vm.prank(friend);
        hook.configure(
            key,
            VestedBuyHook.Config({buyIsZeroForOne: false, immediateBps: 1_000, cliff: 1 days, duration: 2 days, endsAt: endsAt})
        );

        PoolId id = key.toId();
        (bool buyIsZeroForOne, uint16 immediateBps, uint32 cliff, uint32 duration,) = hook.configOf(id);
        assertFalse(buyIsZeroForOne);
        assertEq(immediateBps, 1_000);
        assertEq(cliff, 1 days);
        assertEq(duration, 2 days);

        manager.initialize(key, SQRT_PRICE_1_1);
        vm.expectRevert(PoolConfigurable.PoolAlreadyInitialized.selector);
        hook.configure(
            key,
            VestedBuyHook.Config({buyIsZeroForOne: true, immediateBps: 9_000, cliff: 0, duration: 0, endsAt: endsAt})
        );
    }

    function test_aPoolCannotBeInitializedWithoutAConfiguration() public {
        PoolKey memory key = PoolKey(currency0, currency1, 3000, 10, IHooks(address(hook)));
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.afterInitialize.selector,
                abi.encodeWithSelector(PoolConfigurable.PoolNotConfigured.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        manager.initialize(key, SQRT_PRICE_1_1);
    }

    function test_anExactOutputBuyIsRefusedWithTheHooksOwnError() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.afterSwap.selector,
                abi.encodeWithSelector(VestedBuyHook.ExactOutputBuysRefused.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        swap(poolKey, true, 1e16, ZERO_BYTES);
    }

    function test_anExactOutputSellIsNotAffected() public {
        // Only the buy direction is vested. Selling the launched token for an exact amount of the other side is ordinary.
        uint256 before0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        swap(poolKey, false, 1e16, ZERO_BYTES);
        assertEq(IERC20(Currency.unwrap(currency0)).balanceOf(address(this)) - before0, 1e16);
    }

    function test_anExactOutputBuyIsAllowedOnceTheWindowHasClosed() public {
        vm.warp(endsAt);
        uint256 before1 = IERC20(Currency.unwrap(currency1)).balanceOf(address(this));
        swap(poolKey, true, 1e16, ZERO_BYTES);
        assertEq(IERC20(Currency.unwrap(currency1)).balanceOf(address(this)) - before1, 1e16);
    }

    function test_theHookHoldsTheUnclaimedTokensAsClaimsOnThePoolManager() public {
        swap(poolKey, true, -1e17, abi.encode(address(this)));
        uint256 total = _total(address(this));
        uint256 id = currency1.toId();
        assertEq(manager.balanceOf(address(hook), id), total, "every vested token is held as a claim");
        assertEq(IERC20(Currency.unwrap(currency1)).balanceOf(address(hook)), 0, "the hook holds no tokens directly");

        vm.warp(block.timestamp + CLIFF + DURATION / 2);
        uint256 got = hook.claim(poolKey, address(this));
        assertEq(manager.balanceOf(address(hook), id), total - got, "only the unclaimed rest is still held");
    }

    function test_aClaimCanBePaidToAnyAddress() public {
        swap(poolKey, true, -1e17, abi.encode(address(this)));
        vm.warp(block.timestamp + CLIFF + DURATION);
        uint256 owed = hook.claimable(poolId, address(this));

        hook.claim(poolKey, friend);
        assertEq(IERC20(Currency.unwrap(currency1)).balanceOf(friend), owed);
    }

    function test_onlyTheGrantHolderCanClaimIt() public {
        swap(poolKey, true, -1e17, abi.encode(victim));
        vm.warp(block.timestamp + CLIFF + DURATION);

        vm.expectRevert(VestedBuyHook.NothingVested.selector);
        hook.claim(poolKey, address(this));
        assertGt(hook.claimable(poolId, victim), 0, "the holder's grant is untouched");
    }

    function test_aClaimCannotBeMadeFromInsideAnUnlock() public {
        ClaimsInsideAnUnlock batcher = new ClaimsInsideAnUnlock(manager, hook, poolKey);
        swap(poolKey, true, -1e17, abi.encode(address(batcher)));
        vm.warp(block.timestamp + CLIFF + DURATION);

        // The claim opens its own unlock to pay out, and v4 allows only one at a time.
        vm.expectRevert(IPoolManager.AlreadyUnlocked.selector);
        batcher.run();
    }

    function test_aPoolThatBuysCurrency0PaysItsClaimsInCurrency0() public {
        PoolKey memory key = _launch(30, false, IMMEDIATE, endsAt);
        PoolId id = key.toId();

        // currency0 is the launched token here, so buying it means selling currency1.
        swap(key, false, -1e17, abi.encode(address(this)));
        (uint128 total,,) = hook.grantOf(id, address(this));
        assertGt(total, 0);

        vm.warp(block.timestamp + CLIFF + DURATION);
        uint256 before0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        uint256 before1 = IERC20(Currency.unwrap(currency1)).balanceOf(address(this));
        hook.claim(key, address(this));
        assertEq(IERC20(Currency.unwrap(currency0)).balanceOf(address(this)) - before0, total);
        assertEq(IERC20(Currency.unwrap(currency1)).balanceOf(address(this)), before1, "the other currency is untouched");
    }

    function test_aFullImmediateShareVestsNothing() public {
        PoolKey memory key = _launch(30, true, 10_000, endsAt);
        uint256 before1 = IERC20(Currency.unwrap(currency1)).balanceOf(address(this));

        swap(key, true, -1e17, abi.encode(address(this)));

        (uint128 total,,) = hook.grantOf(key.toId(), address(this));
        assertEq(total, 0, "100% immediate leaves nothing to vest");
        assertGt(IERC20(Currency.unwrap(currency1)).balanceOf(address(this)), before1);
    }
}
