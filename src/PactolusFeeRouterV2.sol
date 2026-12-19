// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "./lib/FullMath.sol";
import {TickMath} from "./lib/TickMath.sol";
import {PoolKey, SwapParams, IPoolManager, IUnlockCallback, IStateView} from "./interfaces/IUniswapV4.sol";
import {PactolusBase} from "./PactolusBase.sol";

interface IFeeVaultV2 {
    function claimFees() external returns (uint256, uint256);
}

interface IStakingRewardsV2 {
    function notifyReward(address token, uint256 amount) external payable;
    function usdc() external view returns (address);
}

/// @title PactolusFeeRouterV2
/// @notice The vaults' `feeRecipient`. 100% of the performance fee that reaches it goes to the PCTLS stakers:
///         native HYPE and USDC as they are, other tokens after a guarded swap. No buyback, no treasury share.
///
///         V2 = V1 plus routes that can be ADDED after deployment, through a public timelock, and routes on pools
///         with a hook and/or a dynamic fee (Montra launches) or a static fee up to 5%.
///
///         What the owner can do (and nothing else):
///         - proposeRoute -> applyRoute after `timelockDelay` (>= 1 day, within GRACE): add or replace the route of
///           one fee token. The route is public on-chain for the whole delay.
///         - removeRoute: instant. Only STOPS selling that token (it then accumulates here, as in V1).
///         - transferOwnership -> acceptOwnership (same timelock, two-step).
///         The owner can NOT move tokens, change the staking contract, change the tip, change the guards, or call
///         anything that sends value. There is no rescue / sweep: tokens only ever leave as (a) a swap on a route,
///         (b) HYPE / USDC to PactolusStaking, (c) the fixed caller tip.
///
///         Flow (anyone), same ABI as V1
///         1. collect(vaults)     calls claimFees() on each vault; the fees land here in the pools' tokens.
///         2. distribute(token)   HYPE / USDC: the whole balance goes to PactolusStaking (streamed over 7 days there).
///         3. poke(token)         records the route's pool price into its slow reference.
///         4. convert(token, ..)  sells a fee token on its route under the guards below. The output is HYPE / USDC
///                                (then distribute) or another routed token (multi-hop: convert that one next).
///
///         Route rules (checked at propose AND at apply)
///         - The pool is initialised; the token is in it; HYPE / USDC are never sold; one route per token.
///         - Hook: none, or one whose permission bits cannot touch liquidity removal (same FORBIDDEN_HOOK_FLAGS as
///           PactolusFactoryV8). The hook's codehash is recorded at propose, must be unchanged at apply, and is
///           pinned: convert() and poke() revert (HookChanged) if it ever changes afterwards.
///         - Fee: static fee <= maxFee, or the dynamic-fee flag (0x800000). maxFee <= 5% and bounds the TOTAL cost
///           of a swap (LP fee + any hook tax) on top of the price limit; convert() refuses when the pool's current
///           dynamic lpFee is above it, and checks the output against it after the swap.
///         - The output token is HYPE / USDC or a token whose route chain reaches HYPE / USDC within MAX_HOPS
///           without coming back (no cycles that would just burn fees).
///
///         Swap guards (no trusted price: everything comes from the pool, over time) — as V1
///         - Slow reference per route: poke() moves it toward the current pool price, at most REF_STEP_BPS per
///           REF_INTERVAL (0.5% per 30 min).
///         - Sustained price: a swap needs MIN_AGREE pokes in a row (>= 30 min apart) within BAND_BPS of the
///           reference, a reference younger than MAX_REF_AGE, and the pool within BAND_BPS of it right now.
///         - Price limit: sqrtPriceLimit at reference -/+ IMPACT_BPS. Pools whose hook refuses partial fills
///           (Montra) then revert instead of filling partly; nothing is lost, maxSwap must fit the pool's depth.
///         - Output floor (new): got >= amountUsed valued at that limit price, minus maxFee (and 1 bp rounding).
///           This holds whatever the hook does to the swap (dynamic fee override, return deltas).
///         - Size and rate: at most `maxSwap` per swap, one swap per SWAP_INTERVAL per route.
///         - The caller's minOut can only make a swap stricter. The caller gets tipBps of the output (<= 0.5%).
contract PactolusFeeRouterV2 is PactolusBase, IUnlockCallback {
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    IStakingRewardsV2 public immutable staking;
    address public immutable usdc;
    uint16 public immutable tipBps;
    uint32 public immutable timelockDelay;

    uint32 public constant REF_INTERVAL = 30 minutes;
    uint16 public constant REF_STEP_BPS = 50;
    uint16 public constant BAND_BPS = 100;
    uint16 public constant IMPACT_BPS = 100;
    uint32 public constant MAX_REF_AGE = 2 hours;
    uint8 public constant MIN_AGREE = 2;
    uint32 public constant SWAP_INTERVAL = 30 minutes;
    uint16 public constant MAX_TIP_BPS = 50;
    uint24 public constant MAX_POOL_FEE = 50_000; // 5%: cap on maxFee (meme pools charge 4%)
    uint24 public constant DYNAMIC_FEE_FLAG = 0x800000;
    uint8 public constant MAX_HOPS = 3;
    uint32 public constant GRACE = 3 days;
    /// @dev same as PactolusFactoryV8: beforeRemoveLiquidity, afterRemoveLiquidity, afterAdd/RemoveLiquidityReturnDelta
    uint160 public constant FORBIDDEN_HOOK_FLAGS = (1 << 9) | (1 << 8) | (1 << 1) | (1 << 0);
    uint256 private constant Q96 = 2 ** 96;

    /// @dev the first 9 fields are V1's `routes()` layout (keeper compatible); V2 fields are appended
    struct Route {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        uint160 refSqrtPriceX96;
        uint64 refUpdatedAt;
        uint64 lastSwapAt;
        uint8 agree;       // pokes in a row that found the pool within the band of the reference
        uint256 maxSwap;   // per swap, in tokenIn units
        address hooks;
        uint24 maxFee;     // max total swap cost (LP fee + hook tax), in pips (1e6 = 100%)
        bytes32 hookCodeHash;
    }

    struct RouteInit {
        address tokenIn;
        PoolKey key;
        uint256 maxSwap;
        uint24 maxFee;
    }

    struct Pending {
        PoolKey key;
        uint256 maxSwap;
        uint24 maxFee;
        bytes32 hookCodeHash;
        uint64 readyAt;
    }

    mapping(address => Route) public routes; // tokenIn => the pool it is sold on
    address[] public routedTokens;
    mapping(address => Pending) public pendingRoute; // tokenIn => proposed route

    address public owner;
    address public pendingOwner;
    uint64 public ownerReadyAt;

    bool private _inUnlock;

    event Collected(address indexed vault, bool ok);
    event Distributed(address indexed token, uint256 amount);
    event Converted(address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 amountOut, uint256 tip);
    event ReferencePrice(address indexed tokenIn, uint160 sqrtPriceX96, uint8 agree);
    event RouteProposed(address indexed tokenIn, bytes32 indexed poolId, address hooks, uint24 fee, uint256 maxSwap, uint24 maxFee, uint64 readyAt);
    event RouteSet(address indexed tokenIn, bytes32 indexed poolId, address hooks, uint24 fee, uint256 maxSwap, uint24 maxFee);
    event RouteRemoved(address indexed tokenIn);
    event OwnershipTransferQueued(address indexed to, uint64 readyAt);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotPayout();
    error NoRoute();
    error NotSettled();
    error StaleReference();
    error PriceDeviation();
    error TooSoon();
    error Slippage();
    error BadCallback();
    error ZeroAmount();
    error NotOwner();
    error NotReady();
    error HookNotAllowed();
    error HookChanged();
    error FeeTooHigh();
    error BadRoute();

    constructor(
        IPoolManager _pm, IStateView _sv, address _staking, uint16 _tipBps, address _owner, uint32 _timelockDelay,
        RouteInit[] memory _routes
    ) {
        if (_staking.code.length == 0 || _tipBps > MAX_TIP_BPS || _owner == address(0)
            || _timelockDelay < 1 days || _timelockDelay > 30 days) revert BadConfig();
        (poolManager, stateView, staking, tipBps, timelockDelay) = (_pm, _sv, IStakingRewardsV2(_staking), _tipBps, _timelockDelay);
        usdc = IStakingRewardsV2(_staking).usdc();
        owner = _owner;
        // initial routes (public in the constructor args); outputs must already be payout or listed earlier
        for (uint256 i; i < _routes.length; i++) {
            RouteInit memory ri = _routes[i];
            bytes32 h = _checkRoute(ri.tokenIn, ri.key, ri.maxSwap, ri.maxFee);
            _setRoute(ri.tokenIn, ri.key, ri.maxSwap, ri.maxFee, h);
        }
    }

    receive() external payable {}

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    function isPayout(address token) public view returns (bool) { return token == address(0) || token == usdc; }
    function getRoutedTokens() external view returns (address[] memory) { return routedTokens; }

    function hookPermissionsOk(address hook) public pure returns (bool) {
        return uint160(hook) & FORBIDDEN_HOOK_FLAGS == 0;
    }

    function routeKey(address tokenIn) public view returns (PoolKey memory) {
        Route storage r = routes[tokenIn];
        return PoolKey(r.currency0, r.currency1, r.fee, r.tickSpacing, r.hooks);
    }

    // ------------------------------------------------------------------ anyone
    /// @notice Pull the performance fees of `vaults` (they must have this contract as feeRecipient). A vault that
    ///         fails is skipped.
    function collect(address[] calldata vaults) external nonReentrant {
        for (uint256 i; i < vaults.length; i++) {
            (bool ok,) = vaults[i].call(abi.encodeCall(IFeeVaultV2.claimFees, ()));
            emit Collected(vaults[i], ok);
        }
    }

    /// @notice Send everything held in HYPE (address(0)) or USDC to the stakers.
    function distribute(address token) external nonReentrant returns (uint256 amount) {
        if (!isPayout(token)) revert NotPayout();
        amount = _balOf(token);
        if (amount == 0) return 0;
        if (token == address(0)) {
            staking.notifyReward{value: amount}(token, amount);
        } else {
            _approve(token, amount);
            staking.notifyReward(token, amount);
        }
        emit Distributed(token, amount);
    }

    /// @notice Record the pool price of `tokenIn`'s route: the reference moves toward it by at most REF_STEP_BPS,
    ///         once per REF_INTERVAL.
    function poke(address tokenIn) external nonReentrant {
        Route storage r = routes[tokenIn];
        uint160 ref = r.refSqrtPriceX96;
        if (ref == 0) revert NoRoute();
        if (block.timestamp < uint256(r.refUpdatedAt) + REF_INTERVAL) revert TooSoon();
        Route memory m = r;
        _hookUnchanged(m);
        (uint160 pool,) = _poolState(m);
        uint8 agree = _within(ref, pool, BAND_BPS) ? (r.agree < type(uint8).max ? r.agree + 1 : r.agree) : 0;
        uint160 lo = _shift(ref, false, REF_STEP_BPS);
        uint160 hi = _shift(ref, true, REF_STEP_BPS);
        ref = pool < lo ? lo : pool > hi ? hi : pool;
        (r.refSqrtPriceX96, r.refUpdatedAt, r.agree) = (ref, uint64(block.timestamp), agree);
        emit ReferencePrice(tokenIn, ref, agree);
    }

    /// @notice Sell a fee token on its route: always min(balance, maxSwap); `amountIn` is ignored (kept for the ABI).
    ///         The output stays here for distribute() (or the next convert); the caller gets the tip.
    function convert(address tokenIn, uint256 amountIn, uint256 minOut)
        external nonReentrant returns (uint256 used, uint256 got)
    {
        Route storage rs = routes[tokenIn];
        Route memory r = rs;
        uint160 ref = r.refSqrtPriceX96;
        if (ref == 0) revert NoRoute();
        _hookUnchanged(r);
        if (r.agree < MIN_AGREE) revert NotSettled();
        if (block.timestamp > uint256(r.refUpdatedAt) + MAX_REF_AGE) revert StaleReference();
        if (r.lastSwapAt != 0 && block.timestamp < uint256(r.lastSwapAt) + SWAP_INTERVAL) revert TooSoon();
        (uint160 pool, uint24 lpFee) = _poolState(r);
        if (!_within(ref, pool, BAND_BPS)) revert PriceDeviation();
        if (r.fee == DYNAMIC_FEE_FLAG && lpFee > r.maxFee) revert FeeTooHigh();
        // always the full slot (balance, capped at maxSwap): a caller can't burn the 30-minute slot on dust
        uint256 bal = _balOf(tokenIn);
        amountIn = bal < r.maxSwap ? bal : r.maxSwap;
        if (amountIn == 0) revert ZeroAmount();
        rs.lastSwapAt = uint64(block.timestamp);

        bool zeroForOne = tokenIn == r.currency0;
        address out = zeroForOne ? r.currency1 : r.currency0;
        uint160 lim = _shift(ref, !zeroForOne, IMPACT_BPS);
        PoolKey memory key = PoolKey(r.currency0, r.currency1, r.fee, r.tickSpacing, r.hooks);
        SwapParams memory sp = SwapParams(zeroForOne, -int256(amountIn), lim);
        _inUnlock = true;
        int256 delta = abi.decode(poolManager.unlock(abi.encode(key, sp)), (int256));
        _inUnlock = false;
        (int128 d0, int128 d1) = (int128(delta >> 128), int128(delta));
        (int128 dIn, int128 dOut) = zeroForOne ? (d0, d1) : (d1, d0);
        used = dIn < 0 ? uint256(uint128(-dIn)) : 0;
        got = dOut > 0 ? uint256(uint128(dOut)) : 0;
        if (used > amountIn) revert Slippage();
        // whatever the pool / hook did: the output is worth at least `used` at the limit price, minus maxFee
        uint256 floor = _quote(used, lim, zeroForOne) * (1e6 - uint256(r.maxFee)) / 1e6 * 9_999 / 10_000;
        if (got == 0 || got < minOut || got < floor) revert Slippage();
        uint256 tip = got * tipBps / 10_000;
        if (tip > 0) _send(out, msg.sender, tip);
        emit Converted(tokenIn, out, used, got, tip);
    }

    // ------------------------------------------------------------------ owner: add / remove routes only
    /// @notice Queue a new (or replacement) route for `tokenIn`. Applicable after timelockDelay, for GRACE.
    function proposeRoute(address tokenIn, PoolKey calldata key, uint256 maxSwap, uint24 maxFee) external onlyOwner {
        bytes32 h = _checkRoute(tokenIn, key, maxSwap, maxFee);
        uint64 readyAt = uint64(block.timestamp + timelockDelay);
        pendingRoute[tokenIn] = Pending(key, maxSwap, maxFee, h, readyAt);
        emit RouteProposed(tokenIn, keccak256(abi.encode(key)), key.hooks, key.fee, maxSwap, maxFee, readyAt);
    }

    /// @notice Activate a proposed route once its timelock has passed. The hook code must be the one proposed.
    function applyRoute(address tokenIn) external onlyOwner {
        Pending memory p = pendingRoute[tokenIn];
        if (p.readyAt == 0 || block.timestamp < p.readyAt || block.timestamp > uint256(p.readyAt) + GRACE) revert NotReady();
        bytes32 h = _checkRoute(tokenIn, p.key, p.maxSwap, p.maxFee);
        if (h != p.hookCodeHash) revert HookChanged();
        delete pendingRoute[tokenIn];
        _setRoute(tokenIn, p.key, p.maxSwap, p.maxFee, h);
    }

    /// @notice Stop selling `tokenIn` (instant; also drops a pending proposal). Its balance stays here.
    function removeRoute(address tokenIn) external onlyOwner {
        delete pendingRoute[tokenIn];
        if (routes[tokenIn].refSqrtPriceX96 == 0) return;
        delete routes[tokenIn];
        uint256 n = routedTokens.length;
        for (uint256 i; i < n; i++) {
            if (routedTokens[i] == tokenIn) {
                routedTokens[i] = routedTokens[n - 1];
                routedTokens.pop();
                break;
            }
        }
        emit RouteRemoved(tokenIn);
    }

    function transferOwnership(address o) external onlyOwner {
        (pendingOwner, ownerReadyAt) = (o, uint64(block.timestamp + timelockDelay));
        emit OwnershipTransferQueued(o, ownerReadyAt);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        uint64 at = ownerReadyAt;
        if (at == 0 || block.timestamp < at || block.timestamp > uint256(at) + GRACE) revert NotReady();
        emit OwnershipTransferred(owner, pendingOwner);
        (owner, pendingOwner, ownerReadyAt) = (pendingOwner, address(0), 0);
    }

    // ------------------------------------------------------------------ v4
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager) || !_inUnlock) revert BadCallback();
        (PoolKey memory key, SwapParams memory sp) = abi.decode(data, (PoolKey, SwapParams));
        int256 delta = poolManager.swap(key, sp, "");
        _settleOne(key.currency0, int128(delta >> 128));
        _settleOne(key.currency1, int128(delta));
        return abi.encode(delta);
    }

    function _settleOne(address c, int128 amt) internal {
        if (amt < 0) {
            uint256 owe = uint256(uint128(-amt));
            if (c == address(0)) {
                poolManager.settle{value: owe}();
            } else {
                poolManager.sync(c);
                _send(c, address(poolManager), owe);
                poolManager.settle();
            }
        } else if (amt > 0) {
            poolManager.take(c, address(this), uint256(uint128(amt)));
        }
    }

    // ------------------------------------------------------------------ internals
    /// @dev validates a route; returns the hook's codehash (0 for hookless)
    function _checkRoute(address tokenIn, PoolKey memory k, uint256 maxSwap, uint24 maxFee)
        internal view returns (bytes32 hookHash)
    {
        if (k.currency0 >= k.currency1 || k.tickSpacing <= 0 || (tokenIn != k.currency0 && tokenIn != k.currency1)
            || isPayout(tokenIn) || maxSwap == 0 || maxFee > MAX_POOL_FEE) revert BadRoute();
        if (k.fee == DYNAMIC_FEE_FLAG) {
            if (k.hooks == address(0)) revert BadRoute(); // a dynamic fee needs a hook to set it
        } else if (k.fee > maxFee) {
            revert FeeTooHigh();
        }
        if (k.hooks != address(0)) {
            if (k.hooks.code.length == 0 || !hookPermissionsOk(k.hooks)) revert HookNotAllowed();
            hookHash = k.hooks.codehash;
        }
        (uint160 p,,,) = stateView.getSlot0(keccak256(abi.encode(k)));
        if (p == 0) revert BadRoute(); // pool must exist
        // the output must reach HYPE / USDC through existing routes, without coming back to tokenIn
        address t = tokenIn == k.currency0 ? k.currency1 : k.currency0;
        for (uint256 i; i < MAX_HOPS; i++) {
            if (isPayout(t)) return hookHash;
            if (t == tokenIn || routes[t].refSqrtPriceX96 == 0) revert BadRoute();
            Route storage nx = routes[t];
            t = t == nx.currency0 ? nx.currency1 : nx.currency0;
        }
        if (!isPayout(t)) revert BadRoute();
    }

    function _setRoute(address tokenIn, PoolKey memory k, uint256 maxSwap, uint24 maxFee, bytes32 h) internal {
        Route storage r = routes[tokenIn];
        if (r.refSqrtPriceX96 == 0) routedTokens.push(tokenIn);
        uint64 lastSwap = r.lastSwapAt; // a replacement keeps the rate limit
        (uint160 p,,,) = stateView.getSlot0(keccak256(abi.encode(k)));
        routes[tokenIn] = Route(
            k.currency0, k.currency1, k.fee, k.tickSpacing, p, uint64(block.timestamp), lastSwap, 0, maxSwap,
            k.hooks, maxFee, h
        );
        emit RouteSet(tokenIn, keccak256(abi.encode(k)), k.hooks, k.fee, maxSwap, maxFee);
        emit ReferencePrice(tokenIn, p, 0);
    }

    function _hookUnchanged(Route memory r) internal view {
        if (r.hooks != address(0) && r.hooks.codehash != r.hookCodeHash) revert HookChanged();
    }

    /// @dev value of `amt` of the input token in the output token at sqrt price `p` (rounded down)
    function _quote(uint256 amt, uint160 p, bool zeroForOne) internal pure returns (uint256) {
        return zeroForOne
            ? FullMath.mulDiv(FullMath.mulDiv(amt, p, Q96), p, Q96)
            : FullMath.mulDiv(FullMath.mulDiv(amt, Q96, p), Q96, p);
    }

    /// @dev sqrt price moved by `bps` (in price terms) up or down
    function _shift(uint160 p, bool up, uint16 bps) internal pure returns (uint160) {
        uint256 x = uint256(bps) * 1e14;
        uint256 l = uint256(p) * _isqrt((up ? 1e18 + x : 1e18 - x) * 1e18) / 1e18;
        if (l <= TickMath.MIN_SQRT_PRICE) return TickMath.MIN_SQRT_PRICE + 1;
        if (l >= TickMath.MAX_SQRT_PRICE) return TickMath.MAX_SQRT_PRICE - 1;
        return uint160(l);
    }

    /// @dev current sqrt price and lpFee (the last dynamic fee for dynamic-fee pools)
    function _poolState(Route memory r) internal view returns (uint160 sqrtP, uint24 lpFee) {
        (sqrtP,,, lpFee) = stateView.getSlot0(keccak256(abi.encode(PoolKey(r.currency0, r.currency1, r.fee, r.tickSpacing, r.hooks))));
    }

    function _approve(address t, uint256 v) internal {
        (bool ok, bytes memory r) = t.call(abi.encodeWithSignature("approve(address,uint256)", address(staking), v));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }

    function _within(uint160 a, uint160 b, uint16 bps) internal pure returns (bool) {
        uint256 r = FullMath.mulDiv(b, Q96, a);
        if (r > 2 * Q96) return false;
        r = FullMath.mulDiv(r, r, Q96);
        uint256 dev = Q96 * bps / 10_000;
        return r <= Q96 + dev && r >= Q96 - dev;
    }

    function _isqrt(uint256 y) internal pure returns (uint256 z) {
        if (y < 4) return y == 0 ? 0 : 1;
        z = y;
        uint256 x = y / 2 + 1;
        while (x < z) { z = x; x = (y / x + x) / 2; }
    }
}
