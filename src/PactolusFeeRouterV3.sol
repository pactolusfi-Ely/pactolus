// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "./lib/FullMath.sol";
import {TickMath} from "./lib/TickMath.sol";
import {PoolKey, SwapParams, IPoolManager, IUnlockCallback, IStateView} from "./interfaces/IUniswapV4.sol";
import {PactolusBase} from "./PactolusBase.sol";

interface IFeeSource {
    function claimFees() external returns (uint256, uint256);
    function claimProtocolFees(address to) external returns (uint256, uint256); // PactolusRangeOrders
}

interface IWrappedNative {
    function withdraw(uint256 amount) external;
}

interface IStakingRewards {
    function notifyReward(address token, uint256 amount) external payable;
    function usdc() external view returns (address);
}

/// @title PactolusFeeRouterV3
/// @notice The vaults' `feeRecipient`. 100% of the performance fee that reaches it goes to the PCTLS stakers:
///         native HYPE and USDC as they are, WHYPE unwrapped 1:1, other tokens after a guarded swap. No buyback, no
///         treasury share.
///
///         V3 = V2 plus
///         - a reference that was not updated for MAX_REF_AGE starts its agreement count over;
///         - dispute(): anyone, at any time, clears the agreement of a route whose reference sits below the market;
///         - a daily bound: no sale while the reference is more than slackBps() worse for the seller than its recent
///           best, a value that fades by twice that per day;
///         - a new or replaced route sells nothing before FIRST_AGREE agreeing pokes in total (at least 12 hours);
///         - every route has its own pace, `stepBps`: how fast its reference follows the pool. A token that moves half
///           its price in a day needs a faster one than a stable token, or its reference never catches up;
///         - WHYPE counts as payout (unwrapped by distribute), and collect() also claims Range Orders fees;
///         - the timelock is at least MIN_TIMELOCK (3 days).
///
///         What the owner can do (and nothing else):
///         - proposeRoute -> applyRoute after `timelockDelay` (within GRACE): add or replace the route of one fee
///           token. The route is public on-chain for the whole delay. applyRoute takes the lowest and highest pool
///           price it may start from, see there.
///         - removeRoute: instant. Only STOPS selling that token (it then accumulates here).
///         - transferOwnership -> acceptOwnership (same timelock, two-step).
///         The owner can NOT move tokens directly, change the staking contract, the tip or the guards.
///
///         WHAT YOU TRUST
///         - The owner key. Whoever holds it, a thief included, can propose a route to a pool of their own making and,
///           once the timelock is over, have every routed fee token here and all that arrives later sold there for
///           next to nothing. The contract cannot tell a bad pool from a good one: the route is public for the whole
///           timelock, and somebody has to look. The owner can also stop all sales by removing routes, for any time.
///         - HYPE, WHYPE and USDC held here never depend on a route or on the owner.
///         - A token without a route stays here until the owner adds one.
///         - No keeper key: everything below can be called by anyone. The prices come from the pools themselves, and
///           nobody has to hold a pool away from the market to bend them: one short push per slot, undone in the same
///           transaction, is enough. While nobody disputes, sales can get worse by up to about 5% plus 10% a day on a
///           route with the slowest pace, 15% plus 30% a day on the fast ones. Disputes only limit this: whoever stays
///           just inside the dispute line (the band plus DISPUTE_BPS) is never disputed, and may step over it in the
///           transaction that sells: with the price limit sales can then be about 3.5% worse on the slowest pace, 8% at
///           pace 200 and 11% on the fastest, for as long as it is repeated. What keeps this from paying is not the pace but the size: maxSwap must stay small against the
///           liquidity that others have in the pool, so that moving the pool costs more in fees than a sale brings.
///           Somebody who does not mind losing money can still do it. Check maxSwap again when that liquidity shrinks.
///         - Such a push can also stop the sales of a route: a poke() or dispute() at a pushed price starts its agreement
///           over, and one in every second interval is enough. It costs the pool's fees each time and brings nothing; the
///           tokens wait here until it ends, or the owner gives the route another pool.
///
///         Flow (anyone)
///         1. collect(sources)    calls claimFees() on each vault, or claimProtocolFees(this) on PactolusRangeOrders.
///         2. distribute(token)   HYPE / WHYPE / USDC: the whole balance goes to PactolusStaking.
///         3. poke(token)         records the route's pool price into its slow reference.
///         4. dispute(token)      see above; costs an honest caller only gas.
///         5. convert(token, ..)  sells a fee token on its route under the guards below. The output is a payout token
///                                (then distribute) or another routed token (multi-hop: convert that one next).
///
///         Route rules (checked at propose AND at apply)
///         - The pool is initialised; the token is in it; payout tokens are never sold; one route per token.
///         - Hook: none, or one whose permission bits cannot touch liquidity removal. Its codehash is recorded at
///           propose, must be unchanged at apply, and is pinned: convert() and poke() revert if it changes. (For a
///           hook behind a proxy this pins the proxy only; the output floor below is what protects a sale.)
///         - Fee: static fee plus 1,000 <= maxFee, or the dynamic-fee flag. maxFee <= 5% bounds the TOTAL cost of a swap (pool
///           fee + any hook tax) on top of the price limit; convert() checks the output against it after the swap.
///           The 1,000 are the largest protocol fee Uniswap can add, at any time.
///         - The output token is a payout token, or one whose route chain reaches one within MAX_HOPS, no cycles.
///           convert() asks this again: when a later step is removed, the sales before it stop too.
///
///         Swap guards (no trusted price: everything comes from the pool, over time)
///         - Slow reference per route: at most stepBps (0.5% to 3%) per REF_INTERVAL (30 min) toward the pool.
///         - Sustained price: the last MIN_AGREE pokes (>= 30 min apart) found the pool within the band (two steps) of the
///           reference and nobody disputed since, a reference younger than MAX_REF_AGE, and the pool within the band of
///           it right now. Before the first sale also FIRST_AGREE such pokes in total. A dispute stops sales until
///           MIN_AGREE is reached again and takes DISPUTE_COST off that total, so no single one can hold a new route up
///           for longer than an old one.
///         - Daily bound (see above). After a sharp fall, sales wait until it has faded.
///         - Price limit: reference -/+ IMPACT_BPS. Pools whose hook refuses partial fills then revert instead.
///         - Output floor: got >= amountUsed valued at that limit price, minus maxFee (and 1 bp rounding).
///         - Size and rate: at most `maxSwap` per swap and per SWAP_INTERVAL, per route: a swap of less uses up only its
///           part of the interval, so up to twice maxSwap can go within one. Choose maxSwap small against the pool's depth.
///         - The caller's minOut can only make a swap stricter. The caller gets tipBps of the output (<= 0.5%).
contract PactolusFeeRouterV3 is PactolusBase, IUnlockCallback {
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    IStakingRewards public immutable staking;
    address public immutable usdc;
    address public immutable whype; // wrapped HYPE (WETH9 style), 0 = none
    uint16 public immutable tipBps;
    uint32 public immutable timelockDelay;

    uint32 public constant REF_INTERVAL = 30 minutes;
    uint16 public constant MIN_STEP_BPS = 50;     // slowest and fastest pace a route can have
    uint16 public constant MAX_STEP_BPS = 300;
    uint16 public constant IMPACT_BPS = 100;
    uint32 public constant MAX_REF_AGE = 2 hours;
    uint8 public constant MIN_AGREE = 2;
    uint8 public constant FIRST_AGREE = 24;       // in total, before the first sale of a route
    uint8 public constant DISPUTE_COST = 2;       // what a dispute takes off that total
    uint256 public constant SOURCE_GAS = 2_000_000; // most gas one source can use in collect()
    uint256 private constant NO_SUCH_CALL_GAS = 100_000; // a call that failed with less gas than this did nothing
    uint32 public constant SWAP_INTERVAL = 30 minutes;
    uint16 public constant MAX_TIP_BPS = 50;
    uint24 public constant MAX_POOL_FEE = 50_000; // 5%: cap on maxFee (meme pools charge 4%)
    uint24 public constant DYNAMIC_FEE_FLAG = 0x800000;
    uint8 public constant MAX_HOPS = 3;
    uint32 public constant GRACE = 3 days;
    uint32 public constant MIN_TIMELOCK = 3 days;
    uint16 public constant DISPUTE_BPS = 100;     // dispute(): the pool pays the band plus this more than the reference
    uint16 public constant MAX_SLACK_BPS = 1500;  // see slackBps
    /// @dev beforeRemoveLiquidity, afterRemoveLiquidity, afterAddLiquidityReturnDelta, afterRemoveLiquidityReturnDelta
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
        uint8 agree;       // undisputed pokes in a row that found the pool within the band of the reference
        uint256 maxSwap;   // per swap, in tokenIn units
        address hooks;
        uint24 maxFee;     // max total swap cost (LP fee + hook tax), in pips (1e6 = 100%)
        bytes32 hookCodeHash;
        uint16 stepBps;    // pace: most the reference moves per poke; band = twice this
    }

    struct RouteInit {
        address tokenIn;
        PoolKey key;
        uint256 maxSwap;
        uint24 maxFee;
        uint16 stepBps;
        uint160 minSqrtPriceX96; // the pool has to be inside these two when the route is set
        uint160 maxSqrtPriceX96;
    }

    struct Pending {
        PoolKey key;
        uint256 maxSwap;
        uint24 maxFee;
        uint16 stepBps;
        bytes32 hookCodeHash;
        uint64 readyAt;
    }

    mapping(address => Route) public routes; // tokenIn => the pool it is sold on
    address[] public routedTokens;
    /// @notice best recent reference of a route (highest sqrt price when currency0 is sold, lowest when currency1 is)
    mapping(address => uint160) public peakSqrtPriceX96;
    /// @notice agreeing pokes of a route since it was set, up to FIRST_AGREE; from there on it stays
    mapping(address => uint8) public agreedInTotal;
    mapping(address => Pending) public pendingRoute; // tokenIn => proposed route

    address public owner;
    address public pendingOwner;
    uint64 public ownerReadyAt;

    bool private _inUnlock;

    event Collected(address indexed vault, bool ok);
    event Distributed(address indexed token, uint256 amount);
    event Converted(address indexed tokenIn, address indexed tokenOut, uint256 amountIn, uint256 amountOut, uint256 tip);
    event ReferencePrice(address indexed tokenIn, uint160 sqrtPriceX96, uint8 agree);
    event Disputed(address indexed tokenIn, address indexed by);
    event RouteProposed(address indexed tokenIn, bytes32 indexed poolId, address hooks, uint24 fee, uint256 maxSwap, uint24 maxFee, uint16 stepBps, uint64 readyAt);
    event RouteSet(address indexed tokenIn, bytes32 indexed poolId, address hooks, uint24 fee, uint256 maxSwap, uint24 maxFee, uint16 stepBps);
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
    error NothingToDispute();
    error BelowRecentPrice();
    error PriceOutOfRange();

    constructor(
        IPoolManager _pm, IStateView _sv, address _staking, address _whype, uint16 _tipBps, address _owner, uint32 _timelockDelay,
        RouteInit[] memory _routes
    ) {
        if (_staking.code.length == 0 || _tipBps > MAX_TIP_BPS || _owner == address(0)
            || _timelockDelay < MIN_TIMELOCK || _timelockDelay > 30 days
            || (_whype != address(0) && _whype.code.length == 0)) revert BadConfig();
        (poolManager, stateView, staking, tipBps, timelockDelay) = (_pm, _sv, IStakingRewards(_staking), _tipBps, _timelockDelay);
        usdc = IStakingRewards(_staking).usdc();
        whype = _whype;
        owner = _owner;
        // initial routes (public in the constructor args); outputs must already be payout or listed earlier
        for (uint256 i; i < _routes.length; i++) {
            RouteInit memory ri = _routes[i];
            bytes32 h = _checkRoute(ri.tokenIn, ri.key, ri.maxSwap, ri.maxFee, ri.stepBps);
            _setRoute(ri.tokenIn, ri.key, ri.maxSwap, ri.maxFee, ri.stepBps, h, ri.minSqrtPriceX96, ri.maxSqrtPriceX96);
        }
    }

    receive() external payable {}

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @notice Tokens that reach the stakers without a swap: HYPE, USDC, and WHYPE (unwrapped).
    function isPayout(address token) public view returns (bool) {
        return token == address(0) || token == usdc || token == whype;
    }

    function getRoutedTokens() external view returns (address[] memory) { return routedTokens; }

    function hookPermissionsOk(address hook) public pure returns (bool) {
        return uint160(hook) & FORBIDDEN_HOOK_FLAGS == 0;
    }

    function routeKey(address tokenIn) public view returns (PoolKey memory) {
        Route storage r = routes[tokenIn];
        return PoolKey(r.currency0, r.currency1, r.fee, r.tickSpacing, r.hooks);
    }

    /// @notice The route has had enough agreeing pokes for its first sale.
    function proven(address tokenIn) public view returns (bool) { return agreedInTotal[tokenIn] >= FIRST_AGREE; }

    /// @notice How far the reference may be below its recent best for a sale; that best fades by twice this per day.
    function slackBps(uint16 stepBps) public pure returns (uint16) {
        return stepBps * 10 < MAX_SLACK_BPS ? stepBps * 10 : MAX_SLACK_BPS;
    }

    // ------------------------------------------------------------------ anyone
    /// @notice Pull the performance fees of `vaults`: Pactolus vaults, or PactolusRangeOrders (they must have this
    ///         contract as feeRecipient). One that fails, or needs more than SOURCE_GAS, is skipped.
    function collect(address[] calldata vaults) external nonReentrant {
        for (uint256 i; i < vaults.length; i++) {
            uint256 left = gasleft();
            bool ok = _claim(vaults[i], abi.encodeCall(IFeeSource.claimFees, ()));
            // a source without claimFees() fails at once; one that failed after real work is not asked again
            if (!ok && left - gasleft() < NO_SUCH_CALL_GAS) {
                ok = _claim(vaults[i], abi.encodeCall(IFeeSource.claimProtocolFees, (address(this))));
            }
            emit Collected(vaults[i], ok);
        }
    }

    /// @dev Call a source with at most SOURCE_GAS. What it returns is not copied: its size must not cost us anything.
    function _claim(address source, bytes memory data) internal returns (bool ok) {
        uint256 g = SOURCE_GAS;
        assembly ("memory-safe") { ok := call(g, source, 0, add(data, 32), mload(data), 0, 0) }
    }

    /// @notice Send everything held in HYPE (address(0)), WHYPE (as HYPE) or USDC to the stakers.
    function distribute(address token) external nonReentrant returns (uint256 amount) {
        if (!isPayout(token)) revert NotPayout();
        if (token != address(0) && token == whype) {
            uint256 w = _balOf(token);
            if (w > 0) IWrappedNative(token).withdraw(w);
            token = address(0);
        }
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

    /// @notice Record the pool price of `tokenIn`'s route: the reference moves toward it by at most its step,
    ///         once per REF_INTERVAL. After a gap of more than MAX_REF_AGE the pokes in a row start over.
    function poke(address tokenIn) external nonReentrant {
        Route storage r = routes[tokenIn];
        uint160 ref = r.refSqrtPriceX96;
        if (ref == 0) revert NoRoute();
        if (block.timestamp < uint256(r.refUpdatedAt) + REF_INTERVAL) revert TooSoon();
        Route memory m = r;
        _hookUnchanged(m);
        (uint160 pool,) = _poolState(m);
        uint256 dt = block.timestamp - r.refUpdatedAt;
        uint8 agree = dt > MAX_REF_AGE || !_within(ref, pool, 2 * m.stepBps)
            ? 0 : r.agree < type(uint8).max ? r.agree + 1 : r.agree;
        uint160 lo = _shift(ref, false, m.stepBps);
        uint160 hi = _shift(ref, true, m.stepBps);
        ref = pool < lo ? lo : pool > hi ? hi : pool;
        (r.refSqrtPriceX96, r.refUpdatedAt, r.agree) = (ref, uint64(block.timestamp), agree);
        if (agree > 0 && !proven(tokenIn)) agreedInTotal[tokenIn]++;
        // the recent best fades toward the reference; real time counts, because the reference itself cannot jump
        bool sell0 = tokenIn == m.currency0;
        uint256 fade = dt * 2 * slackBps(m.stepBps) * 1e14 / 1 days;
        uint160 peak = fade >= 1e18 ? ref : _shiftX(peakSqrtPriceX96[tokenIn], !sell0, fade);
        peakSqrtPriceX96[tokenIn] = (sell0 ? ref > peak : ref < peak) ? ref : peak;
        emit ReferencePrice(tokenIn, ref, agree);
    }

    /// @notice Anyone, any time: when the pool pays more than the band plus DISPUTE_BPS above the reference, the
    ///         reference is not the market price; the pokes in a row start over, so nothing is sold at it.
    function dispute(address tokenIn) external nonReentrant {
        Route storage r = routes[tokenIn];
        if (r.agree == 0) revert NothingToDispute();
        (uint160 pool,) = _poolState(r);
        bool sell0 = tokenIn == r.currency0;
        uint160 line = _shift(r.refSqrtPriceX96, sell0, 2 * r.stepBps + DISPUTE_BPS);
        if (sell0 ? pool <= line : pool >= line) revert NothingToDispute();
        r.agree = 0;
        if (!proven(tokenIn)) {
            uint8 n = agreedInTotal[tokenIn];
            agreedInTotal[tokenIn] = n > DISPUTE_COST ? n - DISPUTE_COST : 0;
        }
        emit Disputed(tokenIn, msg.sender);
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
        if (r.agree < MIN_AGREE || !proven(tokenIn)) revert NotSettled();
        if (block.timestamp > uint256(r.refUpdatedAt) + MAX_REF_AGE) revert StaleReference();
        if (r.lastSwapAt != 0 && block.timestamp < uint256(r.lastSwapAt) + SWAP_INTERVAL) revert TooSoon();
        (uint160 pool, uint24 lpFee) = _poolState(r);
        if (!_within(ref, pool, 2 * r.stepBps)) revert PriceDeviation();
        if (r.fee == DYNAMIC_FEE_FLAG && lpFee > r.maxFee) revert FeeTooHigh();
        // always as much as there is, up to maxSwap: the caller has no say in it
        uint256 bal = _balOf(tokenIn);
        amountIn = bal < r.maxSwap ? bal : r.maxSwap;
        if (amountIn == 0) revert ZeroAmount();
        rs.lastSwapAt = uint64(block.timestamp); // until the pool has said how much it took, below

        bool zeroForOne = tokenIn == r.currency0;
        uint160 worst = _shift(peakSqrtPriceX96[tokenIn], !zeroForOne, slackBps(r.stepBps));
        if (zeroForOne ? ref < worst : ref > worst) revert BelowRecentPrice();
        address out = zeroForOne ? r.currency1 : r.currency0;
        _reachesPayout(out, tokenIn); // another route of the chain may have changed since this one was applied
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
        // only the part of the slot that was sold is gone: a sale of dust, out of this balance or this pool, is not the slot
        rs.lastSwapAt = uint64(block.timestamp - SWAP_INTERVAL + FullMath.mulDivRoundingUp(SWAP_INTERVAL, used, r.maxSwap));
        // whatever the pool / hook did: the output is worth at least `used` at the limit price, minus maxFee
        uint256 floor = _quote(used, lim, zeroForOne) * (1e6 - uint256(r.maxFee)) / 1e6 * 9_999 / 10_000;
        if (got == 0 || got < minOut || got < floor) revert Slippage();
        uint256 tip = got * tipBps / 10_000;
        if (tip > 0) _send(out, msg.sender, tip);
        emit Converted(tokenIn, out, used, got, tip);
    }

    // ------------------------------------------------------------------ owner: add / remove routes only
    /// @notice Queue a new (or replacement) route for `tokenIn`. Applicable after timelockDelay, for GRACE.
    function proposeRoute(address tokenIn, PoolKey calldata key, uint256 maxSwap, uint24 maxFee, uint16 stepBps) external onlyOwner {
        bytes32 h = _checkRoute(tokenIn, key, maxSwap, maxFee, stepBps);
        uint64 readyAt = uint64(block.timestamp + timelockDelay);
        pendingRoute[tokenIn] = Pending(key, maxSwap, maxFee, stepBps, h, readyAt);
        emit RouteProposed(tokenIn, keccak256(abi.encode(key)), key.hooks, key.fee, maxSwap, maxFee, stepBps, readyAt);
    }

    /// @notice Activate a proposed route once its timelock has passed. The hook code must be the one proposed.
    ///         The pool's price of this moment becomes the first reference and the recent best of the route. Somebody who
    ///         pushes the pool just before and back right after could so keep honest sales waiting for weeks, so the call
    ///         reverts unless the pool is between the two given sqrt prices (both included). Take them from a price
    ///         outside this pool, a few percent apart: 0 and the maximum switch this check off. A call that reverts
    ///         changes nothing: until GRACE is over it can be repeated, also with other prices, without a new proposal.
    function applyRoute(address tokenIn, uint160 minSqrtPriceX96, uint160 maxSqrtPriceX96) external onlyOwner {
        Pending memory p = pendingRoute[tokenIn];
        if (p.readyAt == 0 || block.timestamp < p.readyAt || block.timestamp > uint256(p.readyAt) + GRACE) revert NotReady();
        bytes32 h = _checkRoute(tokenIn, p.key, p.maxSwap, p.maxFee, p.stepBps);
        if (h != p.hookCodeHash) revert HookChanged();
        delete pendingRoute[tokenIn];
        _setRoute(tokenIn, p.key, p.maxSwap, p.maxFee, p.stepBps, h, minSqrtPriceX96, maxSqrtPriceX96);
    }

    /// @notice Stop selling `tokenIn` (instant; also drops a pending proposal). Its balance stays here.
    function removeRoute(address tokenIn) external onlyOwner {
        delete pendingRoute[tokenIn];
        if (routes[tokenIn].refSqrtPriceX96 == 0) return;
        delete routes[tokenIn];
        delete peakSqrtPriceX96[tokenIn];
        delete agreedInTotal[tokenIn];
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
    function _checkRoute(address tokenIn, PoolKey memory k, uint256 maxSwap, uint24 maxFee, uint16 stepBps)
        internal view returns (bytes32 hookHash)
    {
        if (k.currency0 >= k.currency1 || k.tickSpacing <= 0 || (tokenIn != k.currency0 && tokenIn != k.currency1)
            || isPayout(tokenIn) || maxSwap == 0 || maxFee > MAX_POOL_FEE
            || stepBps < MIN_STEP_BPS || stepBps > MAX_STEP_BPS) revert BadRoute();
        if (k.fee == DYNAMIC_FEE_FLAG) {
            if (k.hooks == address(0)) revert BadRoute(); // a dynamic fee needs a hook to set it
        } else if (uint256(k.fee) + 1_000 > maxFee) { // room for the largest protocol fee of Uniswap v4
            revert FeeTooHigh();
        }
        if (k.hooks != address(0)) {
            if (k.hooks.code.length == 0 || !hookPermissionsOk(k.hooks)) revert HookNotAllowed();
            hookHash = k.hooks.codehash;
        }
        (uint160 p,,,) = stateView.getSlot0(keccak256(abi.encode(k)));
        if (p == 0) revert BadRoute(); // pool must exist
        _reachesPayout(tokenIn == k.currency0 ? k.currency1 : k.currency0, tokenIn);
    }

    /// @dev `t`, sold for by the route of `tokenIn`, must be a payout token or reach one through the present routes, without
    ///      coming back to tokenIn
    function _reachesPayout(address t, address tokenIn) internal view {
        for (uint256 i; i < MAX_HOPS; i++) {
            if (isPayout(t)) return;
            if (t == tokenIn || routes[t].refSqrtPriceX96 == 0) revert BadRoute();
            Route storage nx = routes[t];
            t = t == nx.currency0 ? nx.currency1 : nx.currency0;
        }
        if (!isPayout(t)) revert BadRoute();
    }

    function _setRoute(
        address tokenIn, PoolKey memory k, uint256 maxSwap, uint24 maxFee, uint16 stepBps, bytes32 h, uint160 minP, uint160 maxP
    ) internal {
        Route storage r = routes[tokenIn];
        if (r.refSqrtPriceX96 == 0) routedTokens.push(tokenIn);
        uint64 lastSwap = r.lastSwapAt; // a replacement keeps the rate limit
        (uint160 p,,,) = stateView.getSlot0(keccak256(abi.encode(k)));
        if (p < minP || p > maxP) revert PriceOutOfRange();
        routes[tokenIn] = Route(
            k.currency0, k.currency1, k.fee, k.tickSpacing, p, uint64(block.timestamp), lastSwap, 0, maxSwap,
            k.hooks, maxFee, h, stepBps
        );
        peakSqrtPriceX96[tokenIn] = p;
        delete agreedInTotal[tokenIn];
        emit RouteSet(tokenIn, keccak256(abi.encode(k)), k.hooks, k.fee, maxSwap, maxFee, stepBps);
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
        return _shiftX(p, up, uint256(bps) * 1e14);
    }

    /// @dev same, `x` scaled by 1e18
    function _shiftX(uint160 p, bool up, uint256 x) internal pure returns (uint160) {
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
