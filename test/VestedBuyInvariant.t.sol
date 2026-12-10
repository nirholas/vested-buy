// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {CommonBase} from "forge-std/Base.sol";
import {StdCheats} from "forge-std/StdCheats.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {VestedBuyHook} from "src/hooks/VestedBuyHook.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/// @dev Trades two pools on one hook, one that vests currency1 and one that vests currency0, with buys and sells of
/// both kinds, buys that name somebody else and buys that name nobody, claims by every holder, and time moving through
/// cliffs, schedules and the end of the vesting window. Every outcome is checked against the hook's stated rules.
contract VestedBuyHandler is CommonBase, StdCheats, StdUtils {
    uint256 internal constant BPS = 10_000;

    VestedBuyHook public immutable hook;
    IPoolManager public immutable manager;
    PoolSwapTest public immutable router;

    PoolKey[2] internal keys;

    /// @dev Accounts 0 to 2 are named in `hookData`. Account 3 is the router, which a buy that names nobody vests to.
    address[4] public accounts;

    // The handler's own record of every grant, per pool and account.
    mapping(uint256 => mapping(address => uint256)) public ghostTotal;
    mapping(uint256 => mapping(address => uint256)) public ghostClaimed;
    mapping(uint256 => mapping(address => uint256)) public ghostStart;
    uint256 public latestStart;

    bool public WithheldTheWrongShare;
    bool public BuyerShortChanged;
    bool public SellWasVested;
    bool public ExactOutputBuyAccepted;
    bool public ClosedWindowStillVested;
    bool public PermittedSwapRefused;
    bool public ClaimPaidTheWrongAmount;
    bool public ClaimTouchedTheOtherCurrency;
    bool public ClaimRefusedWhileOwed;
    bool public ClaimPaidWhileNothingOwed;

    /// @dev Handler calls so far in this run, so the window can be closed late in every run.
    uint256 public calls;

    modifier counted() {
        calls++;
        _;
    }

    uint256 public vestedBuys;
    uint256 public unvestedBuys;
    uint256 public sells;
    uint256 public refusedExactOutputBuys;
    uint256 public claimsPaid;
    uint256 public claimsRefused;
    uint256 public restartsOfAnUnlockedGrant;

    constructor(VestedBuyHook _hook, IPoolManager _manager, PoolSwapTest _router, PoolKey memory a, PoolKey memory b) {
        hook = _hook;
        manager = _manager;
        router = _router;
        keys[0] = a;
        keys[1] = b;

        accounts[0] = address(0xA0);
        accounts[1] = address(0xA1);
        accounts[2] = address(0xA2);
        accounts[3] = address(_router);

        IERC20(Currency.unwrap(a.currency0)).approve(address(_router), type(uint256).max);
        IERC20(Currency.unwrap(a.currency1)).approve(address(_router), type(uint256).max);
    }

    function key(uint256 p) external view returns (PoolKey memory) {
        return keys[p];
    }

    function account(uint256 i) external view returns (address) {
        return accounts[i];
    }

    function _config(uint256 p) internal view returns (bool buyIsZeroForOne, uint16 immediateBps) {
        (buyIsZeroForOne, immediateBps,,,) = hook.configOf(keys[p].toId());
    }

    function _grant(uint256 p, address who) internal view returns (uint256 total, uint256 claimed, uint256 start) {
        (uint128 t, uint128 c, uint64 s) = hook.grantOf(keys[p].toId(), who);
        return (t, c, s);
    }

    function _swap(uint256 p, bool zeroForOne, int256 amountSpecified, bytes memory hookData)
        internal
        returns (bool ok, BalanceDelta delta)
    {
        try router.swap(
            keys[p],
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: amountSpecified,
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            hookData
        ) returns (
            BalanceDelta d
        ) {
            return (true, d);
        } catch {
            return (false, delta);
        }
    }

    struct BuyState {
        uint256 p;
        address holder;
        uint16 immediateBps;
        bool buyIsZeroForOne;
        bool open;
        bool hadUnlocked;
        uint256 totalBefore;
        uint256 heldBefore;
    }

    /// @dev An exact-input buy, naming one of the accounts or nobody. While the window is open the hook withholds
    /// exactly the non-immediate share of the gross fill and restarts the named grant's schedule; after it closes the
    /// buy is ordinary.
    function buy(uint256 pool, uint256 who, uint256 amount) external counted {
        BuyState memory st;
        st.p = bound(pool, 0, 1);
        uint256 a = bound(who, 0, accounts.length - 1);
        st.holder = accounts[a];
        (st.buyIsZeroForOne, st.immediateBps) = _config(st.p);
        st.open = hook.vestingActive(keys[st.p].toId());
        (st.totalBefore,,) = _grant(st.p, st.holder);
        st.hadUnlocked = hook.unlocked(keys[st.p].toId(), st.holder) > 0;
        st.heldBefore = manager.balanceOf(address(hook), _bought(st.p).toId());

        (bool ok, BalanceDelta delta) = _swap(
            st.p, st.buyIsZeroForOne, -int256(bound(amount, 1e9, 1e18)), a == 3 ? bytes("") : abi.encode(st.holder)
        );
        if (!ok) {
            PermittedSwapRefused = true;
            return;
        }
        _checkBuy(st, st.buyIsZeroForOne ? delta.amount1() : delta.amount0());
    }

    function _checkBuy(BuyState memory st, int128 got) internal {
        (uint256 totalAfter,, uint256 startAfter) = _grant(st.p, st.holder);
        uint256 withheld = totalAfter - st.totalBefore;
        if (manager.balanceOf(address(hook), _bought(st.p).toId()) - st.heldBefore != withheld) {
            WithheldTheWrongShare = true;
        }

        if (!st.open) {
            if (withheld != 0) ClosedWindowStillVested = true;
            unvestedBuys++;
            return;
        }

        if (got < 0) {
            BuyerShortChanged = true;
            return;
        }
        uint256 gross = uint256(uint128(got)) + withheld;
        if (withheld != gross * (BPS - st.immediateBps) / BPS) WithheldTheWrongShare = true;

        if (withheld > 0) {
            if (startAfter != block.timestamp) WithheldTheWrongShare = true;
            ghostTotal[st.p][st.holder] += withheld;
            ghostStart[st.p][st.holder] = block.timestamp;
            latestStart = block.timestamp;
            if (st.hadUnlocked) restartsOfAnUnlockedGrant++;
            vestedBuys++;
        }
    }

    /// @dev An exact-output buy. Refused while the window is open, because vesting it is not expressible; ordinary
    /// once it has closed.
    function buyExactOutput(uint256 pool, uint256 amount) external counted {
        uint256 p = bound(pool, 0, 1);
        (bool buyIsZeroForOne,) = _config(p);
        bool open = hook.vestingActive(keys[p].toId());

        (bool ok,) = _swap(p, buyIsZeroForOne, int256(bound(amount, 1e9, 1e17)), abi.encode(accounts[0]));
        if (open) {
            if (ok) ExactOutputBuyAccepted = true;
            else refusedExactOutputBuys++;
        } else {
            if (!ok) PermittedSwapRefused = true;
            else unvestedBuys++;
        }
    }

    /// @dev A sell, exact-input or exact-output, naming an account. Selling is never vested.
    function sell(uint256 pool, bool exactInput, uint256 amount) external counted {
        uint256 p = bound(pool, 0, 1);
        (bool buyIsZeroForOne,) = _config(p);
        uint256 held0 = manager.balanceOf(address(hook), keys[p].currency0.toId());
        uint256 held1 = manager.balanceOf(address(hook), keys[p].currency1.toId());
        (uint256 totalBefore,,) = _grant(p, accounts[0]);

        int256 specified = exactInput ? -int256(bound(amount, 1e9, 1e18)) : int256(bound(amount, 1e9, 1e17));
        (bool ok,) = _swap(p, !buyIsZeroForOne, specified, abi.encode(accounts[0]));
        if (!ok) {
            PermittedSwapRefused = true;
            return;
        }

        (uint256 totalAfter,,) = _grant(p, accounts[0]);
        if (
            totalAfter != totalBefore || manager.balanceOf(address(hook), keys[p].currency0.toId()) != held0
                || manager.balanceOf(address(hook), keys[p].currency1.toId()) != held1
        ) SellWasVested = true;
        sells++;
    }

    /// @dev A holder claims to themselves. It pays exactly what is claimable, in the bought currency only, or reverts
    /// when nothing is.
    function claim(uint256 pool, uint256 who) external counted {
        uint256 p = bound(pool, 0, 1);
        address holder = accounts[bound(who, 0, accounts.length - 1)];
        uint256 owed = hook.claimable(keys[p].toId(), holder);
        IERC20 bought = IERC20(Currency.unwrap(_bought(p)));
        IERC20 other = IERC20(Currency.unwrap(_other(p)));
        uint256 boughtBefore = bought.balanceOf(holder);
        uint256 otherBefore = other.balanceOf(holder);

        vm.prank(holder);
        try hook.claim(keys[p], holder) returns (uint256 paid) {
            if (owed == 0) ClaimPaidWhileNothingOwed = true;
            if (paid != owed || bought.balanceOf(holder) - boughtBefore != owed) ClaimPaidTheWrongAmount = true;
            if (other.balanceOf(holder) != otherBefore) ClaimTouchedTheOtherCurrency = true;
            ghostClaimed[p][holder] += paid;
            claimsPaid++;
        } catch {
            if (owed != 0) ClaimRefusedWhileOwed = true;
            claimsRefused++;
        }
    }

    /// @dev Time moves a minute to four days at a time. Small steps can leave a run inside the window to the end, so
    /// after 120 calls a warp jumps to the window's close plus up to four days, and every run also trades after it.
    function warp(uint256 secondsAhead) external counted {
        uint256 step = bound(secondsAhead, 1 minutes, 4 days);
        (,,,, uint64 endsAt) = hook.configOf(keys[0].toId());
        if (calls >= 120 && block.timestamp < endsAt) vm.warp(uint256(endsAt) + step);
        else vm.warp(block.timestamp + step);
    }

    function _bought(uint256 p) internal view returns (Currency) {
        (bool buyIsZeroForOne,) = _config(p);
        return buyIsZeroForOne ? keys[p].currency1 : keys[p].currency0;
    }

    function _other(uint256 p) internal view returns (Currency) {
        (bool buyIsZeroForOne,) = _config(p);
        return buyIsZeroForOne ? keys[p].currency0 : keys[p].currency1;
    }
}

/// @dev Invariants of the vesting hook: every unclaimed vested token is held as a claim on the PoolManager in the
/// right currency, every grant matches what the buys put in and the claims took out, the unlock schedule is exactly
/// the stated linear schedule from the latest buy, a holder can never take more than they were granted, and every
/// grant can be claimed in full once its schedule has run.
contract VestedBuyInvariantTest is ForgeTest {
    VestedBuyHook internal hook;
    VestedBuyHandler internal handler;

    uint160 internal constant FLAGS =
        uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG);
    uint32 internal constant CLIFF = 2 days;
    uint32 internal constant DURATION = 10 days;

    function setUp() public {
        setUpForge();
        vm.warp(1_800_000_000);
        hook = VestedBuyHook(
            deployHookTo("src/hooks/VestedBuyHook.sol:VestedBuyHook", FLAGS, abi.encode(address(manager)))
        );

        // Pool 0 launches currency1 (buying is zeroForOne), pool 1 launches currency0, both on the one hook, so the
        // hook's claims in each currency are owed to exactly one pool's holders.
        PoolKey memory a = _launch(60, true, 2_000);
        PoolKey memory b = _launch(30, false, 3_500);

        handler = new VestedBuyHandler(hook, manager, swapRouter, a, b);
        IERC20(Currency.unwrap(currency0)).transfer(address(handler), 1e30);
        IERC20(Currency.unwrap(currency1)).transfer(address(handler), 1e30);

        targetContract(address(handler));
    }

    function _launch(int24 tickSpacing, bool buyIsZeroForOne, uint16 immediateBps)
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
                endsAt: uint64(block.timestamp + 30 days)
            })
        );
        manager.initialize(key, SQRT_PRICE_1_1);
        modifyLiquidityRouter.modifyLiquidity(
            key,
            ModifyLiquidityParams(-int24(tickSpacing) * 1000, int24(tickSpacing) * 1000, 1e21, bytes32(0)),
            ZERO_BYTES
        );
    }

    function _outstanding(uint256 p) internal view returns (uint256 owed) {
        PoolId id = handler.key(p).toId();
        for (uint256 i; i < 4; i++) {
            (uint128 total, uint128 claimed,) = hook.grantOf(id, handler.account(i));
            owed += total - claimed;
        }
    }

    /// @dev The hook's claims on the PoolManager are exactly the unclaimed grants, currency by currency.
    function invariant_everyUnclaimedTokenIsHeldAsAClaim() public view {
        assertEq(manager.balanceOf(address(hook), currency1.toId()), _outstanding(0), "currency1 claims");
        assertEq(manager.balanceOf(address(hook), currency0.toId()), _outstanding(1), "currency0 claims");
        assertEq(IERC20(Currency.unwrap(currency0)).balanceOf(address(hook)), 0, "no loose currency0");
        assertEq(IERC20(Currency.unwrap(currency1)).balanceOf(address(hook)), 0, "no loose currency1");
    }

    /// @dev Each grant is exactly what its buys withheld, less what its holder claimed, and starts at its latest buy.
    function invariant_grantsMatchTheBuysAndClaims() public view {
        for (uint256 p; p < 2; p++) {
            PoolId id = handler.key(p).toId();
            for (uint256 i; i < 4; i++) {
                address who = handler.account(i);
                (uint128 total, uint128 claimed, uint64 start) = hook.grantOf(id, who);
                assertEq(total, handler.ghostTotal(p, who), "total");
                assertEq(claimed, handler.ghostClaimed(p, who), "claimed");
                assertEq(start, handler.ghostStart(p, who), "start");
                assertLe(claimed, total, "never claimed more than granted");
            }
        }
    }

    /// @dev The unlocked amount is exactly the linear schedule from the latest buy: nothing before the cliff, all of
    /// it after the duration, and pro rata (rounded down) between, with claimable never above what is still held.
    function invariant_theScheduleIsExactlyLinearFromTheLatestBuy() public view {
        for (uint256 p; p < 2; p++) {
            PoolId id = handler.key(p).toId();
            for (uint256 i; i < 4; i++) {
                address who = handler.account(i);
                (uint128 total, uint128 claimed, uint64 start) = hook.grantOf(id, who);

                uint256 expected;
                uint256 from = uint256(start) + CLIFF;
                if (total == 0 || block.timestamp < from) expected = 0;
                else if (block.timestamp - from >= DURATION) expected = total;
                else expected = uint256(total) * (block.timestamp - from) / DURATION;

                assertEq(hook.unlocked(id, who), expected, "unlocked");
                assertEq(hook.claimable(id, who), expected > claimed ? expected - claimed : 0, "claimable");
                assertLe(hook.claimable(id, who), total - claimed, "claimable is backed");
            }
        }
    }

    function invariant_everyActionFollowedTheHooksRules() public view {
        assertFalse(handler.WithheldTheWrongShare(), "a buy withheld other than the non-immediate share");
        assertFalse(handler.BuyerShortChanged(), "a buyer received a negative amount");
        assertFalse(handler.SellWasVested(), "a sell changed a grant or the hook's claims");
        assertFalse(handler.ExactOutputBuyAccepted(), "an exact-output buy got through an open window");
        assertFalse(handler.ClosedWindowStillVested(), "a buy after the window closed was vested");
        assertFalse(handler.PermittedSwapRefused(), "a swap the hook should allow was refused");
        assertFalse(handler.ClaimPaidTheWrongAmount(), "a claim paid other than what was claimable");
        assertFalse(handler.ClaimTouchedTheOtherCurrency(), "a claim paid in the wrong currency");
        assertFalse(handler.ClaimRefusedWhileOwed(), "a claim was refused while tokens were claimable");
        assertFalse(handler.ClaimPaidWhileNothingOwed(), "a claim paid while nothing was claimable");
    }

    /// @dev Once every schedule has run, every holder claims exactly what they were granted and have not yet taken,
    /// and the hook is left holding nothing.
    function invariant_everyGrantCanBeClaimedInFull() public {
        uint256 snapshot = vm.snapshotState();
        if (handler.latestStart() + CLIFF + DURATION > block.timestamp) {
            vm.warp(handler.latestStart() + CLIFF + DURATION);
        }

        for (uint256 p; p < 2; p++) {
            PoolKey memory key = handler.key(p);
            for (uint256 i; i < 4; i++) {
                address who = handler.account(i);
                (uint128 total, uint128 claimed,) = hook.grantOf(key.toId(), who);
                if (total == claimed) continue;
                vm.prank(who);
                assertEq(hook.claim(key, who), total - claimed, "the whole remainder is claimable");
            }
        }
        assertEq(manager.balanceOf(address(hook), currency0.toId()), 0, "currency0 claims emptied");
        assertEq(manager.balanceOf(address(hook), currency1.toId()), 0, "currency1 claims emptied");

        vm.revertToState(snapshot);
    }

    function afterInvariant() public view {
        assertGt(handler.vestedBuys(), 0, "no buy was ever vested");
        assertGt(handler.unvestedBuys(), 0, "no buy ever landed after the window closed");
        assertGt(handler.restartsOfAnUnlockedGrant(), 0, "no buy ever restarted a grant that had unlocked");
        assertGt(handler.sells(), 0, "nothing was ever sold");
        assertGt(handler.refusedExactOutputBuys(), 0, "no exact-output buy was ever refused");
        assertGt(handler.claimsPaid(), 0, "no claim was ever paid");
        assertGt(handler.claimsRefused(), 0, "no claim was ever refused");
    }
}
