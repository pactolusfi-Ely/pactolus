// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {TickMath} from "../lib/TickMath.sol";
import {FullMath} from "../lib/FullMath.sol";
import {LiquidityAmounts} from "../lib/LiquidityAmounts.sol";
import {IERC20} from "../interfaces/IUniswapV3.sol";
import {PactolusMathCL} from "./PactolusMathCL.sol";
import {PoolAverage} from "./PoolAverage.sol";
import {IRamsesV3Pool, IRamsesGauge, IWrappedNative} from "./IRamsesV3.sol";

interface IPriceCheck {
    /// @notice Reverts unless `sqrtPriceX96` of the vault's pair agrees with fresh outside prices.
    /// @return the price the check itself holds, 0 if it has none
    function check(uint160 sqrtPriceX96) external view returns (uint160);
}

interface IRewardSeller {
    function release() external returns (uint256);
    function vault() external view returns (address);
    function token() external view returns (address);
}

/// @dev Storage, events, errors and internals shared by PactolusVaultCL and PactolusVaultCLModule (same layout).
abstract contract PactolusVaultCLBase {
    // ------------------------------------------------------------------ ERC20 shares
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    PactolusMathCL public immutable math;

    // ------------------------------------------------------------------ fixed in initialize()
    bool public initialized;
    IRamsesV3Pool public pool;
    address public token0;
    address public token1;
    address public wrappedNative;     // WHYPE
    int24 public tickSpacing;
    int24 public rangeWidth;          // base and limit ranges are this wide (ticks)
    int24 public edgeTicks;           // rebalance allowed once the price is this close to a base edge
    uint256 public timelockDelay;

    uint16 internal constant MAX_PERF_FEE = 2000;
    uint256 public constant MAX_SWAP_FEE = 5000;        // 0.5%: above this pool fee the vault does not swap
    uint256 internal constant GRACE = 3 days;
    uint256 internal constant MIN_SHARES = 1000;
    uint256 internal constant Q96 = 1 << 96;
    int24 internal constant LIMIT_SLACK = 100;
    uint256 internal constant RELEASE_GAS = 200_000;
    uint256 internal constant BASE = 0;                 // position index in the pool
    uint256 internal constant LIMIT = 1;

    // ------------------------------------------------------------------ config
    address public owner;
    address public pendingOwner;
    uint64 public pendingOwnerUntil;
    address public keeper;
    address public feeRecipient;
    uint16 public performanceFeeBps;
    bool public paused;
    uint256 public maxTotalSupply;

    enum Change { Keeper, FeeRecipient, PerformanceFee, Params, Rewards, Oracle, Owner }

    struct Params {
        uint32 maxRefAge;             // the reference is too old after this
        uint16 maxDeviationBps;       // pool price vs reference, and reference vs 30-minute average, each on its own
        uint16 maxRefStepBps;         // one post moves the reference by at most this
        uint32 minRefInterval;        // time between posts
        uint16 maxDailyDriftBps;      // anchor speed
        uint16 maxSwapImpactBps;      // rebalance swap: worst price vs anchor, reference and the price before it
        uint16 maxSwapShareBps;       // rebalance swap: at most this share of the input token
        uint32 minRebalanceInterval;
    }
    Params public params;

    address public gauge;             // zero: rewards off
    address public rewardToken;       // e.g. RAM
    address public rewardSeller;      // receives every claim

    address public oracle;            // price check, see PactolusCheckV9: asked by deposits and keeper moves, never by a way out

    mapping(bytes32 => uint256) public readyAt; // hash of a queued change => earliest time

    // ------------------------------------------------------------------ state
    uint160 public refSqrtPriceX96;
    uint64 public refUpdatedAt;
    uint160 public anchorSqrtPriceX96;
    uint64 public anchorAt;
    uint64 public lastRebalance;
    int24 public lower;
    int24 public upper;
    int24 public limitLower;          // limitLower == limitUpper: no limit range
    int24 public limitUpper;
    uint256 public owed0;             // performance fee, not part of the share price
    uint256 public owed1;

    uint160 public recentLowSqrtPriceX96;  // recent low / high of the reference, closing in faster than the anchor
    uint160 public recentHighSqrtPriceX96;
    uint64 public oneSidedAt;
    uint256 public oneSidedUsed;      // used from the daily one-sided allowance, as of oneSidedAt (1e18 = all shares)

    // booked by withdrawOne() for single holders, not part of the share price (see PactolusVaultCLModule)
    struct Waiting { uint128 amount0; uint128 amount1; }
    uint256 public held0;             // in this contract
    uint256 public held1;
    mapping(bytes32 => Waiting) public waiting; // still in the pool, by position key
    mapping(address => mapping(bool => uint256)) public heldOf; // holder => token1? => amount

    uint256 internal _lock;
    address internal _payTo;           // the pool expected to call back right now
    address internal _payToken;        // swaps: the only token it may ask for (zero while minting)
    uint256 internal _payMax;

    // ------------------------------------------------------------------ events / errors
    event Deposit(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdraw(address indexed sender, address indexed to, uint256 shares, uint256 amount0, uint256 amount1);
    event Rebalance(int24 tick, int24 lower, int24 upper, uint256 total0, uint256 total1);
    event LimitPlaced(int24 lower, int24 upper, uint128 liquidity);
    event WithdrawOne(address indexed sender, address indexed to, uint256 shares, bool paid1, uint256 paid, uint256 booked);
    event IdleNotBooked(address indexed holder, bool token1, uint256 shares, uint256 supply); // the balance could not be read
    event HeldClaimed(address indexed holder, address indexed to, bool token1, uint256 amount);
    event FeesEarned(uint256 fees0, uint256 fees1, uint256 perf0, uint256 perf1);
    event FeesClaimed(address indexed to, uint256 amount0, uint256 amount1);
    event ReferencePrice(uint160 sqrtPriceX96, uint160 anchorSqrtPriceX96);
    event RewardsClaimed(uint256 indexed index, int24 tickLower, int24 tickUpper);
    event ChangeQueued(bytes32 indexed id, Change what, bytes data, uint256 readyAt);
    event ChangeCancelled(bytes32 indexed id);
    event ConfigChanged();
    event OwnershipTransferred(address indexed from, address indexed to);

    error Locked();
    error NotOwner();
    error NotKeeper();
    error IsPaused();
    error ZeroShares();
    error CapExceeded();
    error Slippage();
    error PriceDeviation();
    error StaleReference();
    error ReferenceStep();
    error PriceMoved();
    error TooSoon();
    error NotNeeded();
    error BadRange();
    error BadCallback();
    error BadConfig();
    error BadValue();
    error NotReady();
    error TransferFailed();

    modifier nonReentrant() {
        if (_lock != 1) revert Locked();
        _lock = 2;
        _;
        _lock = 1;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyKeeper() {
        if (msg.sender != keeper || msg.sender == address(0)) revert NotKeeper();
        _;
    }

    struct Init {
        IRamsesV3Pool pool;
        address wrappedNative;
        int24 rangeWidth;
        address owner;
        address keeper;
        address feeRecipient;
        uint16 performanceFeeBps;
        uint256 cap;
        uint256 timelockDelay;
        uint16 maxDeviationBps;   // see Params; can be changed later
        uint160 seedSqrtPriceX96; // starting reference and anchor; the factory checks it against the pool
        address oracle;           // price check, see PactolusCheckV9 (0 = none)
        string name;
        string symbol;
    }

    /// @dev the implementation and the module can never be used themselves; clones start uninitialised
    constructor(PactolusMathCL _math) {
        if (address(_math).code.length == 0) revert BadConfig();
        (math, initialized) = (_math, true);
    }

    // ================================================================== views

    function sqrtPrice() public view returns (uint160 sp, int24 tick) { (sp, tick,,,,,) = pool.slot0(); }

    /// @notice the pool's average price over the last 30 minutes
    function twapSqrtPrice() public view returns (uint160) {
        return PoolAverage.sqrtPrice(pool);
    }

    function positionLiquidity() public view returns (uint128) { return _liq(BASE, lower, upper); }

    function limitLiquidity() public view returns (uint128) { return _liq(LIMIT, limitLower, limitUpper); }

    /// @notice What the shares are worth: idle tokens (without owed fees) plus both positions.
    ///         Pool fees count from the moment they are collected (every deposit, compound, rebalance and redeploy).
    function getTotalAmounts() public view returns (uint256 total0, uint256 total1) {
        (uint160 sp,) = sqrtPrice();
        (uint256 a0, uint256 a1) = _amounts(lower, upper, sp, positionLiquidity());
        (uint256 b0, uint256 b1) = _amounts(limitLower, limitUpper, sp, limitLiquidity());
        (total0, total1) = (_bal0() + a0 + b0, _bal1() + a1 + b1);
    }

    // ================================================================== positions

    function _liq(uint256 index, int24 l, int24 u) internal view returns (uint128 liq) {
        if (l < u) (liq,,,,) = pool.positions(_key(index, l, u));
    }

    function _key(uint256 index, int24 l, int24 u) internal view returns (bytes32) {
        return keccak256(abi.encodePacked(address(this), index, l, u));
    }

    /// @dev take liquidity out and collect everything; whatever comes on top of the principal is fees
    function _remove(uint256 index, int24 l, int24 u, uint128 liq) internal returns (uint256 p0, uint256 p1, uint256 n0, uint256 n1) {
        (p0, p1) = pool.burn(index, l, u, liq);
        (uint128 c0, uint128 c1) = pool.collect(address(this), index, l, u, type(uint128).max, type(uint128).max);
        Waiting memory w = waiting[_key(index, l, u)];
        if (w.amount0 > 0 || w.amount1 > 0) {    // booked for somebody
            delete waiting[_key(index, l, u)];
            if (w.amount0 > c0) w.amount0 = c0;
            if (w.amount1 > c1) w.amount1 = c1;
            (held0, held1) = (held0 + w.amount0, held1 + w.amount1);
            (c0, c1) = (c0 - w.amount0, c1 - w.amount1);
        }
        // what counts is what the pool paid out, so this can never fail over a difference
        if (p0 > c0) p0 = c0;
        if (p1 > c1) p1 = c1;
        (uint256 f0, uint256 f1) = (c0 - p0, c1 - p1);
        if (f0 > 0 || f1 > 0) {
            uint256 k0 = f0 * performanceFeeBps / 10_000;
            uint256 k1 = f1 * performanceFeeBps / 10_000;
            (owed0, owed1) = (owed0 + k0, owed1 + k1);
            (n0, n1) = (f0 - k0, f1 - k1);
            emit FeesEarned(f0, f1, k0, k1);
        }
    }

    function _withdrawShare(uint256 index, int24 l, int24 u, uint256 shares, uint256 supply)
        internal returns (uint256 out0, uint256 out1)
    {
        uint128 part = uint128(FullMath.mulDiv(_liq(index, l, u), shares, supply));
        if (part == 0) return (0, 0);
        (uint256 p0, uint256 p1, uint256 n0, uint256 n1) = _remove(index, l, u, part);
        out0 = p0 + FullMath.mulDiv(n0, shares, supply);
        out1 = p1 + FullMath.mulDiv(n1, shares, supply);
    }

    function _removeAll(uint256 index, int24 l, int24 u) internal {
        uint128 liq = _liq(index, l, u);
        if (liq > 0) _remove(index, l, u, liq);
    }

    function _realiseFees() internal {
        if (positionLiquidity() > 0) _remove(BASE, lower, upper, 0);
        if (limitLiquidity() > 0) _remove(LIMIT, limitLower, limitUpper, 0);
    }

    /// @dev add as much idle as fits into a range at the current price
    function _addTo(uint256 index, int24 l, int24 u) internal returns (uint128 liq) {
        if (l >= u) return 0;
        (uint160 sp,) = sqrtPrice();
        liq = LiquidityAmounts.getLiquidityForAmounts(
            sp, TickMath.getSqrtPriceAtTick(l), TickMath.getSqrtPriceAtTick(u), _bal0(), _bal1()
        );
        liq -= liq / 100_000; // the pool rounds what it asks for up
        if (liq <= 1000) return 0;
        liq -= 1;
        _payTo = address(pool);
        pool.mint(address(this), index, l, u, liq, "");
        _payTo = address(0);
    }

    function _addAll() internal {
        _addTo(BASE, lower, upper);
        _addTo(LIMIT, limitLower, limitUpper);
    }

    /// @dev the base range a rebalance would use: centred on the anchor, fixed width
    function _targetRange() internal view returns (int24 l, int24 u) {
        l = _floorTick(TickMath.getTickAtSqrtPrice(anchorSqrtPriceX96)) - rangeWidth / 2;
        u = l + rangeWidth;
    }

    function _checkRange(int24 l, int24 u) internal pure {
        if (l < TickMath.MIN_TICK || u > TickMath.MAX_TICK) revert BadRange();
    }

    function _floorTick(int24 t) internal view returns (int24 c) {
        c = t / tickSpacing * tickSpacing;
        if (t < 0 && c != t) c -= tickSpacing;
    }

    function _amounts(int24 l, int24 u, uint160 sp, uint128 liq) internal pure returns (uint256, uint256) {
        if (liq == 0) return (0, 0);
        return LiquidityAmounts.getAmountsForLiquidity(sp, TickMath.getSqrtPriceAtTick(l), TickMath.getSqrtPriceAtTick(u), liq);
    }

    // ================================================================== checks

    /// @dev Before anything puts liquidity into the pool (deposit, compound, rebalance, redeploy): not paused, the reference is
    ///      fresh, the pool is within maxDeviationBps of it, and the second key's price agrees. Never used by withdrawals.
    /// @return checked the price the check itself holds (0 = none)
    function _checkPrices() internal view returns (uint160 checked) {
        if (paused) revert IsPaused();
        if (block.timestamp > refUpdatedAt + params.maxRefAge) revert StaleReference();
        (uint160 sp,) = sqrtPrice();
        if (!math.within(refSqrtPriceX96, sp, params.maxDeviationBps)) revert PriceDeviation();
        if (oracle != address(0)) checked = IPriceCheck(oracle).check(sp);
    }

    /// @dev this vault, its pool or one of its tokens: never a keeper or a fee recipient
    function _own(address x) internal view returns (bool) {
        return x == address(this) || x == address(pool) || x == token0 || x == token1;
    }

    function _beforeMove() internal {
        _checkPrices();
        if (block.timestamp < lastRebalance + params.minRebalanceInterval) revert TooSoon();
        lastRebalance = uint64(block.timestamp);
    }

    // ================================================================== tokens

    /// @dev idle balances that belong to holders
    function _bal0() internal view returns (uint256) { return _free(token0, owed0 + held0); }

    function _bal1() internal view returns (uint256) { return _free(token1, owed1 + held1); }

    function _free(address t, uint256 reserved) internal view returns (uint256) {
        uint256 b = IERC20(t).balanceOf(address(this));
        return b > reserved ? b - reserved : 0;
    }

    function _pay(address t, address to, uint256 v, bool native) internal {
        if (v == 0) return;
        if (native && t == wrappedNative) {
            IWrappedNative(t).withdraw(v);
            _sendNative(to, v);
        } else {
            _send(t, to, v);
        }
    }

    function _sendNative(address to, uint256 v) internal {
        (bool ok,) = to.call{value: v}("");
        if (!ok) revert TransferFailed();
    }

    /// @return wrapped the part paid with the native coin that came along
    function _pull(address t, uint256 v) internal returns (uint256 wrapped) {
        if (v == 0) return 0;
        if (msg.value > 0 && t == wrappedNative) {
            if (msg.value < v) revert BadValue();
            IWrappedNative(t).deposit{value: v}();
            return v;
        }
        _callToken(t, abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), v)));
    }

    function _send(address t, address to, uint256 v) internal {
        _callToken(t, abi.encodeCall(IERC20.transfer, (to, v)));
    }

    function _callToken(address t, bytes memory data) internal {
        (bool ok, bytes memory r) = t.call(data);
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }

    // ================================================================== ERC20

    function _move(address f, address to, uint256 v) internal {
        balanceOf[f] -= v;
        balanceOf[to] += v;
        emit Transfer(f, to, v);
    }

    function _mint(address to, uint256 v) internal {
        totalSupply += v;
        balanceOf[to] += v;
        emit Transfer(address(0), to, v);
    }

    function _burn(address f, uint256 v) internal {
        balanceOf[f] -= v;
        totalSupply -= v;
        emit Transfer(f, address(0), v);
    }
}

/// @title PactolusVaultCL
/// @notice Auto-ranging liquidity vault for one Ramses V3 (Uniswap v3-style) pool. The sister of the Uniswap v4 vault
///         (PactolusVaultV9), with the same rules and the same math (PactolusMathV9):
///
///         - The keeper only chooses WHEN. Its reference price steps only toward the pool price, by a small amount per
///           interval, and never leaves the pool's own 30-minute average by more than maxDeviationBps. The anchor
///           follows the reference by at most maxDailyDriftBps per day, no further than that average has gone too and
///           only while the price check accepts the reference; ranges are centred on the anchor, and a rebalance swap
///           stays within maxSwapImpactBps of anchor, reference and pool.
///         - Deposits, compounding, rebalancing and redeploying need the pool within maxDeviationBps of the reference
///           and the yes of the price check: a second key's own price, posted minutes ago (PactolusCheckV9).
///         - Withdrawals never depend on the keeper, the second key, the owner, the pause, any price, rewards or the
///           gauge. The vault holds its position directly in the pool (not as a Ramses position NFT), so a withdrawal
///           calls nothing but the pool and the two tokens.
///         - Owner changes wait behind a timelock. Instant owner powers: pause, cap, removing the keeper.
///
///         Two positions: BASE around the anchor, and LIMIT, a one-sided range next to the price for whatever does not
///         fit the base (no swap needed).
///
///         Deposits in any mix: the part in the vault's ratio is pro-rata; the rest is priced at the worst of
///         reference, pool, the check's price, anchor and the recent low and high of the reference, pays a fee to
///         existing holders, and is limited per day (see PactolusMathV9 and PactolusMathCL).
///
///         Rewards: the pool counts them for this position; Ramses must put the vault on its list of authorised
///         claimers before they can be claimed (also for the time before). They are paid straight to a separate
///         PactolusRewardSeller, which sells them and sends the proceeds here over time. The vault never holds,
///         prices or counts reward tokens.
///
///         Announced owner changes, reward claims and the way out for the case that one token cannot be moved are in
///         PactolusVaultCLModule. They run here by delegatecall, on this vault's own storage; the module's address is
///         fixed in the code.
contract PactolusVaultCL is PactolusVaultCLBase {
    address public immutable module;

    constructor(PactolusMathCL _math, address _module) PactolusVaultCLBase(_math) {
        if (_module.code.length == 0 || address(PactolusVaultCLBase(_module).math()) != address(_math)) revert BadConfig();
        module = _module;
    }

    /// @dev everything not found here is looked up in the module
    fallback() external payable {
        address m = module;
        assembly ("memory-safe") {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), m, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch ok
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }

    /// @dev called by the factory in the same transaction that creates the clone
    function initialize(Init calldata p) external {
        if (initialized) revert BadConfig();
        (initialized, _lock) = (true, 1);
        int24 ts = p.pool.tickSpacing();
        if (p.owner == address(0) || p.feeRecipient == address(0) || p.performanceFeeBps > MAX_PERF_FEE
            || p.timelockDelay < 1 days || p.timelockDelay > 30 days || p.maxDeviationBps < 100 || p.maxDeviationBps > 300
            || p.rangeWidth < 4 * ts || p.rangeWidth > 20_000 || (p.rangeWidth / 2) % ts != 0) revert BadConfig();
        pool = p.pool;
        (token0, token1, tickSpacing) = (p.pool.token0(), p.pool.token1(), ts);
        (rangeWidth, edgeTicks) = (p.rangeWidth, p.rangeWidth * 15 / 100);
        (wrappedNative, timelockDelay) = (p.wrappedNative, p.timelockDelay);
        (owner, keeper, feeRecipient) = (p.owner, p.keeper, p.feeRecipient);
        (performanceFeeBps, maxTotalSupply) = (p.performanceFeeBps, p.cap);
        (name, symbol) = (p.name, p.symbol);
        params = Params(15 minutes, p.maxDeviationBps, 50, 1 minutes, 500, 50, 6000, 10 minutes);
        (refSqrtPriceX96, anchorSqrtPriceX96) = (p.seedSqrtPriceX96, p.seedSqrtPriceX96);
        (recentLowSqrtPriceX96, recentHighSqrtPriceX96) = (p.seedSqrtPriceX96, p.seedSqrtPriceX96);
        (refUpdatedAt, anchorAt, oneSidedAt) = (uint64(block.timestamp), uint64(block.timestamp), uint64(block.timestamp));
        oracle = p.oracle;
        if (_own(p.keeper) || _own(p.feeRecipient)) revert BadConfig();
        (lower, upper) = _targetRange();
        _checkRange(lower, upper);
        (, int24 tick) = sqrtPrice();
        emit Rebalance(tick, lower, upper, 0, 0); // the first range
    }

    /// @dev native coin only arrives from unwrapping
    receive() external payable {
        if (msg.sender != wrappedNative) revert BadValue();
    }

    // ================================================================== users

    /// @notice Deposit any mix of the two tokens. Native coin: send it as value; it stands for the wrapped token's
    ///         whole amount, and anything above that amount comes back.
    function deposit(uint256 amount0, uint256 amount1, uint256 minShares, address to)
        external payable nonReentrant
        returns (uint256 shares, uint256 used0, uint256 used1)
    {
        uint160 checked = _checkPrices();
        _releaseRewards();
        _realiseFees();
        (uint160 sp,) = sqrtPrice();
        uint256 supply = totalSupply;
        (used0, used1) = (amount0, amount1);
        if (supply <= MIN_SHARES) {
            // new vault, or everyone left (only the locked starter shares remain): amounts in the base range's ratio
            uint160 sa = TickMath.getSqrtPriceAtTick(lower);
            uint160 sb = TickMath.getSqrtPriceAtTick(upper);
            uint128 liq = LiquidityAmounts.getLiquidityForAmounts(sp, sa, sb, amount0, amount1);
            (used0, used1) = LiquidityAmounts.getAmountsForLiquidity(sp, sa, sb, liq);
            shares = used0 > used1 ? used0 : used1;
            if (shares <= MIN_SHARES) revert ZeroShares();
            if (supply == 0) {
                _mint(address(0xdead), MIN_SHARES);
                shares -= MIN_SHARES;
            }
        } else {
            shares = _price(amount0, amount1, supply, sp, checked);
        }
        if (shares == 0) revert ZeroShares();
        if (shares < minShares) revert Slippage();
        if (totalSupply + shares > maxTotalSupply) revert CapExceeded();

        uint256 change = msg.value;
        change -= _pull(token0, used0);
        change -= _pull(token1, used1);
        if (change > 0 && change == msg.value) revert BadValue(); // no wrapped token here, or none of it needed
        _mint(to, shares);
        if (change > 0) _sendNative(msg.sender, change);
        (uint160 spAfter,) = sqrtPrice();
        if (spAfter != sp) revert PriceMoved();
        _addAll();
        emit Deposit(msg.sender, to, shares, used0, used1);
    }

    /// @dev Reward proceeds that are due belong to those who are here already. Whatever happens there is ignored. It needs
    ///      about 60,000 gas, and a deposit needs several times that afterwards, so it cannot be starved.
    function _releaseRewards() internal {
        address s = rewardSeller;
        bytes4 f = IRewardSeller.release.selector;
        assembly ("memory-safe") {
            mstore(0, f)
            pop(call(RELEASE_GAS, s, 0, 0, 4, 0, 0))
        }
    }

    /// @dev shares for any mix of the two tokens (see PactolusMathV9); called before the tokens arrive
    function _price(uint256 amount0, uint256 amount1, uint256 supply, uint160 sp, uint160 checked) internal returns (uint256 shares) {
        PactolusMathCL.Quote memory q;
        (q.a0, q.a1, q.supply, q.used, q.elapsed) = (amount0, amount1, supply, oneSidedUsed, block.timestamp - oneSidedAt);
        (q.t0, q.t1) = getTotalAmounts();
        if (q.t0 == 0 && q.t1 == 0) revert ZeroShares();
        uint160 ref = refSqrtPriceX96;
        (q.low, q.high) = sp < ref ? (sp, ref) : (ref, sp);
        if (checked != 0 && checked < q.low) q.low = checked;
        if (checked > q.high) q.high = checked;
        uint160 a = anchorSqrtPriceX96;
        (q.wideLow, q.wideHigh) = (recentLowSqrtPriceX96, recentHighSqrtPriceX96);
        if (a < q.wideLow) q.wideLow = a;
        if (a > q.wideHigh) q.wideHigh = a;
        (shares, oneSidedUsed) = math.sharesFor(q);
        oneSidedAt = uint64(block.timestamp);
    }

    /// @notice Burn shares for the pro-rata part of everything the vault holds. Always open. `native`: pay the wrapped
    ///         token out as native coin (if `to` cannot take it, use false).
    function withdraw(uint256 shares, uint256 min0, uint256 min1, address to, bool native)
        external nonReentrant returns (uint256 amount0, uint256 amount1)
    {
        if (shares == 0) revert ZeroShares();
        uint256 supply = totalSupply;
        _burn(msg.sender, shares);
        amount0 = FullMath.mulDiv(_bal0(), shares, supply);
        amount1 = FullMath.mulDiv(_bal1(), shares, supply);
        (uint256 a0, uint256 a1) = _withdrawShare(BASE, lower, upper, shares, supply);
        (uint256 b0, uint256 b1) = _withdrawShare(LIMIT, limitLower, limitUpper, shares, supply);
        (amount0, amount1) = (amount0 + a0 + b0, amount1 + a1 + b1);
        if (amount0 < min0 || amount1 < min1) revert Slippage();
        _pay(token0, to, amount0, native);
        _pay(token1, to, amount1, native);
        emit Withdraw(msg.sender, to, shares, amount0, amount1);
    }

    /// @notice Collect fees and put idle tokens to work. Anyone may call it.
    function compound() external nonReentrant {
        _checkPrices();
        _realiseFees();
        _addAll();
    }

    /// @notice Send the performance fee to its fixed recipient. Anyone may call it.
    function claimFees() external nonReentrant returns (uint256 a0, uint256 a1) {
        (a0, a1) = (owed0, owed1);
        (owed0, owed1) = (0, 0);
        if (a0 > 0) _send(token0, feeRecipient, a0);
        if (a1 > 0) _send(token1, feeRecipient, a1);
        emit FeesClaimed(feeRecipient, a0, a1);
    }

    // ================================================================== keeper

    /// @notice Post a reference price: between the last one and the pool price, at most one step per interval. It may
    ///         leave the pool's 30-minute average by at most maxDeviationBps, unless the step goes toward that average.
    ///         So it can neither be invented nor follow a short push of the pool price.
    function postReferencePrice(uint160 sqrtPriceX96) external onlyKeeper {
        if (block.timestamp < refUpdatedAt + params.minRefInterval) revert TooSoon();
        uint160 ref = refSqrtPriceX96;
        (uint160 sp,) = sqrtPrice();
        if (!_between(ref, sqrtPriceX96, sp) || !math.within(ref, sqrtPriceX96, params.maxRefStepBps)) revert ReferenceStep();
        sp = twapSqrtPrice();
        if (!_between(ref, sqrtPriceX96, sp) && !math.within(sp, sqrtPriceX96, params.maxDeviationBps)) revert PriceDeviation();
        // the slow prices follow only a reference that the check accepts; the time until then is not made up for
        if (_accepts(sqrtPriceX96)) {
            (anchorSqrtPriceX96, recentLowSqrtPriceX96, recentHighSqrtPriceX96) = math.followAverage(
                anchorSqrtPriceX96, recentLowSqrtPriceX96, recentHighSqrtPriceX96, sqrtPriceX96, sp,
                block.timestamp - anchorAt, params.maxDailyDriftBps
            );
        }
        (refSqrtPriceX96, refUpdatedAt, anchorAt) = (sqrtPriceX96, uint64(block.timestamp), uint64(block.timestamp));
        emit ReferencePrice(sqrtPriceX96, anchorSqrtPriceX96);
    }

    function _between(uint160 a, uint160 x, uint160 b) internal pure returns (bool) {
        return a <= b ? (x >= a && x <= b) : (x <= a && x >= b);
    }

    /// @dev does the check agree with this price? One that fails in any way (no answer, too long, out of gas) is a no
    function _accepts(uint160 p) internal view returns (bool ok) {
        address o = oracle;
        if (o == address(0)) return true;
        bytes32 what = bytes32(IPriceCheck.check.selector);
        assembly ("memory-safe") {
            mstore(0, what)
            mstore(4, p)
            ok := staticcall(1500000, o, 0, 36, 0, 32)
            ok := and(ok, eq(returndatasize(), 32))
        }
    }

    /// @notice Re-centre the base on the anchor (only near or outside an edge), with a guarded swap toward the base
    ///         ratio; what is left goes into the limit range next to the price.
    function rebalance() external onlyKeeper nonReentrant {
        _beforeMove();
        (uint160 sp, int24 tick) = sqrtPrice();
        if (tick >= lower + edgeTicks && tick < upper - edgeTicks) revert NotNeeded();
        (int24 nl, int24 nu) = _targetRange();
        _checkRange(nl, nu);
        if (tick < nl || tick >= nu || nl == lower) revert BadRange();

        _removeAll(BASE, lower, upper);
        _removeAll(LIMIT, limitLower, limitUpper);
        (lower, upper) = (nl, nu);

        (uint256 x0, uint256 x1) = _amounts(nl, nu, sp, 1e24);
        (bool zeroForOne, uint256 amountIn) = math.swapPlan(x0, x1, _bal0(), _bal1(), sp, params.maxSwapShareBps);
        if (amountIn > 0 && pool.fee() <= MAX_SWAP_FEE) {
            // no worse than anchor, reference and current price -+ maxSwapImpactBps; the limit range takes what is left
            uint160 limit = math.swapLimit(anchorSqrtPriceX96, refSqrtPriceX96, sp, params.maxSwapImpactBps, zeroForOne);
            if (zeroForOne ? sp > limit : sp < limit) {
                (_payTo, _payToken, _payMax) = (address(pool), zeroForOne ? token0 : token1, amountIn);
                try pool.swap(address(this), zeroForOne, int256(amountIn), limit, "") {} catch {} // no swap is fine too
                (_payTo, _payToken, _payMax) = (address(0), address(0), 0);
            }
        }
        _addTo(BASE, nl, nu);
        _placeLimit();
        (uint256 t0, uint256 t1) = getTotalAmounts();
        (, int24 tickNow) = sqrtPrice();
        emit Rebalance(tickNow, nl, nu, t0, t1);
    }

    /// @notice Re-place the leftover without moving the base and without a swap.
    function redeploy() external onlyKeeper nonReentrant {
        _beforeMove();
        _realiseFees();
        _removeAll(LIMIT, limitLower, limitUpper);
        _addTo(BASE, lower, upper);
        _placeLimit();
    }

    // ================================================================== owner, at once

    function setPaused(bool p) external onlyOwner { paused = p; emit ConfigChanged(); }

    function setCap(uint256 cap) external onlyOwner { maxTotalSupply = cap; emit ConfigChanged(); }

    function revokeKeeper() external onlyOwner { keeper = address(0); emit ConfigChanged(); }

    // ================================================================== pool callbacks

    function uniswapV3MintCallback(uint256 amount0, uint256 amount1, bytes calldata) external {
        if (msg.sender != _payTo || _payToken != address(0)) revert BadCallback();
        if (amount0 > _bal0() || amount1 > _bal1()) revert BadCallback(); // never touches owed fees
        if (amount0 > 0) _send(token0, msg.sender, amount0);
        if (amount1 > 0) _send(token1, msg.sender, amount1);
    }

    function uniswapV3SwapCallback(int256 delta0, int256 delta1, bytes calldata) external {
        uint256 amount = uint256(delta0 > 0 ? delta0 : delta1);
        if (msg.sender != _payTo || _payToken == address(0) || amount > _payMax) revert BadCallback();
        _payMax = 0;
        _send(_payToken, msg.sender, amount);
    }

    /// @dev leftover into a one-sided range next to the price: token0 above it, token1 below. It sells token0 no lower
    ///      than just under the recent high of the reference and buys no higher than just over the recent low
    ///      (width / 16, at most LIMIT_SLACK ticks): after a fast move it starts further away. The old limit position is
    ///      already gone. The value comparison only picks the side.
    function _placeLimit() internal {
        (uint160 sp, int24 tick) = sqrtPrice();
        int24 slack = rangeWidth / 16;
        if (slack > LIMIT_SLACK) slack = LIMIT_SLACK;
        int24 l;
        int24 u;
        if (FullMath.mulDiv(FullMath.mulDiv(_bal0(), sp, Q96), sp, Q96) > _bal1()) {
            int24 t = TickMath.getTickAtSqrtPrice(recentHighSqrtPriceX96) - slack;
            l = _floorTick(t > tick ? t : tick) + tickSpacing;
            u = l + rangeWidth;
        } else {
            int24 t = TickMath.getTickAtSqrtPrice(recentLowSqrtPriceX96) + slack;
            u = _floorTick(t < tick ? t : tick);
            l = u - rangeWidth;
        }
        if (l < TickMath.MIN_TICK || u > TickMath.MAX_TICK) (l, u) = (0, 0);
        (limitLower, limitUpper) = (l, u);
        emit LimitPlaced(l, u, _addTo(LIMIT, l, u));
    }

    // ================================================================== ERC20

    function transfer(address to, uint256 v) external returns (bool) {
        _move(msg.sender, to, v);
        return true;
    }

    function approve(address s, uint256 v) external returns (bool) {
        allowance[msg.sender][s] = v;
        emit Approval(msg.sender, s, v);
        return true;
    }

    function transferFrom(address f, address to, uint256 v) external returns (bool) {
        uint256 a = allowance[f][msg.sender];
        if (a != type(uint256).max) allowance[f][msg.sender] = a - v;
        _move(f, to, v);
        return true;
    }
}


/// @title PactolusVaultCLModule
/// @notice Rarely used functions of PactolusVaultCL, called on a vault's own address. Called directly this contract has
///         no state (never initialised, no owner, no keeper, no shares) and does nothing.
contract PactolusVaultCLModule is PactolusVaultCLBase {
    constructor(PactolusMathCL _math) PactolusVaultCLBase(_math) {}

    /// @notice Claim rewards for one of the vault's positions, current or past (each range is its own position), to
    ///         the reward seller. Needs Ramses to have authorised this vault. Nothing else depends on this call.
    function claimRewards(uint256 index, int24 tickLower, int24 tickUpper) external onlyKeeper nonReentrant {
        if (gauge == address(0)) revert NotNeeded();
        address[] memory tokens = new address[](1);
        tokens[0] = rewardToken;
        IRamsesGauge(gauge).getReward(address(this), index, tickLower, tickUpper, tokens, rewardSeller);
        emit RewardsClaimed(index, tickLower, tickUpper);
    }

    /// @notice The two tokens under the names of the vaults on Uniswap v4, so that the same programs read both kinds.
    function currency0() external view returns (address) { return token0; }
    function currency1() external view returns (address) { return token1; }

    // ================================================================== owner

    /// @notice Announce a change: `data` holds its new values, ABI-encoded (see _apply). Everyone can see it in the event
    ///         for at least timelockDelay before it can take effect. What could not take effect is refused here already.
    function queue(Change what, bytes calldata data) external onlyOwner returns (bytes32 id) {
        _check(what, data);
        id = _id(what, data);
        readyAt[id] = block.timestamp + timelockDelay;
        emit ChangeQueued(id, what, data, readyAt[id]);
    }

    function _id(Change what, bytes calldata data) internal pure returns (bytes32) { return keccak256(abi.encode(what, data)); }

    function cancel(bytes32 id) external onlyOwner {
        delete readyAt[id];
        emit ChangeCancelled(id);
    }

    function execute(Change what, bytes calldata data) external onlyOwner nonReentrant {
        bytes32 id = _id(what, data);
        uint256 at = readyAt[id];
        if (at == 0 || block.timestamp < at || block.timestamp > at + GRACE) revert NotReady();
        delete readyAt[id];
        _apply(what, data);
        emit ConfigChanged();
    }

    /// @dev Keeper (address), FeeRecipient (address), PerformanceFee (uint256 bps), Oracle (address; 0 = none),
    ///      Owner (address, who must accept within GRACE), Params (Params),
    ///      Rewards (address gauge, address token, address seller; gauge 0 switches rewards off)
    function _apply(Change what, bytes calldata data) internal {
        _check(what, data);
        if (what == Change.Params) {
            params = abi.decode(data, (Params));
        } else if (what == Change.Rewards) {
            (gauge, rewardToken, rewardSeller) = abi.decode(data, (address, address, address));
        } else if (what == Change.PerformanceFee) {
            _realiseFees(); // fees earned so far pay the old rate
            performanceFeeBps = uint16(abi.decode(data, (uint256)));
        } else {
            address x = abi.decode(data, (address));
            if (what == Change.Keeper) keeper = x;
            else if (what == Change.FeeRecipient) feeRecipient = x;
            else if (what == Change.Oracle) oracle = x;
            else (pendingOwner, pendingOwnerUntil) = (x, uint64(block.timestamp + GRACE));
        }
    }

    /// @dev are these values possible? Asked when a change is announced and again when it takes effect
    function _check(Change what, bytes calldata data) internal view {
        if (what == Change.Params) {
            Params memory p = abi.decode(data, (Params));
            if (p.maxRefAge < 5 minutes || p.maxRefAge > 1 days || p.maxDeviationBps < 10 || p.maxDeviationBps > 500
                || p.maxRefStepBps < 5 || p.maxRefStepBps > 100 || p.maxRefStepBps > p.maxDeviationBps
                || p.minRefInterval < 1 minutes || p.minRefInterval >= p.maxRefAge
                || p.maxDailyDriftBps < 50 || p.maxDailyDriftBps > 2000
                || p.maxSwapImpactBps < 4 || p.maxSwapImpactBps > 200
                || p.maxSwapShareBps < 100 || p.maxSwapShareBps > 9_000
                || p.minRebalanceInterval < 5 minutes || p.minRebalanceInterval > 1 days) revert BadConfig();
        } else if (what == Change.Rewards) {
            (address g, address t, address r) = abi.decode(data, (address, address, address));
            if (g != address(0) && (t == token0 || t == token1 || r == address(0) || IRamsesGauge(g).pool() != address(pool))) revert BadConfig();
            // Also while claims are off: a seller is asked for its proceeds at every deposit. That it says the right things does not
            // prove what it is: compare its code before announcing it (script/CheckSellerCL.s.sol)
            if (r != address(0) && (r.code.length == 0 || IRewardSeller(r).vault() != address(this) || IRewardSeller(r).token() != t)) revert BadConfig();
        } else if (what == Change.PerformanceFee) {
            if (abi.decode(data, (uint256)) > MAX_PERF_FEE) revert BadConfig();
        } else {
            address x = abi.decode(data, (address));
            if (what == Change.Keeper) {
                if (_own(x)) revert BadConfig();
            } else if (what == Change.FeeRecipient) {
                if (x == address(0) || _own(x)) revert BadConfig();
            } else if (what == Change.Oracle) { // can be replaced, never removed
                if (x.code.length == 0) revert BadConfig();
            }
        }
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        if (block.timestamp > pendingOwnerUntil) revert NotReady();
        emit OwnershipTransferred(owner, msg.sender);
        (owner, pendingOwner) = (msg.sender, address(0));
    }

    // ================================================================== when one token cannot be moved

    /// @notice Way out for the case that one of the two tokens cannot be transferred (paused, or this vault blocked by
    ///         its issuer), which makes every normal withdrawal fail. Burns `shares`, pays the part of the other token
    ///         and books the part of the failing one for the caller: nobody else gets it, and claimHeld() pays it if
    ///         the token ever works again. Not booked: uncollected pool fees in the failing token, and its idle part if
    ///         even the balance cannot be read (then IdleNotBooked is emitted).
    /// @param pay1 true: token1 is paid now, token0 is booked; false: the other way round
    function withdrawOne(uint256 shares, bool pay1, uint256 minPaid, address to, bool native)
        external nonReentrant returns (uint256 paid, uint256 booked)
    {
        if (shares == 0) revert ZeroShares();
        uint256 supply = totalSupply;
        _burn(msg.sender, shares);
        paid = FullMath.mulDiv(pay1 ? _bal1() : _bal0(), shares, supply);
        (uint256 idle, bool known) = _idleIfReadable(!pay1);
        booked = FullMath.mulDiv(idle, shares, supply);
        if (!known) emit IdleNotBooked(msg.sender, !pay1, shares, supply);
        if (pay1) held0 += booked; else held1 += booked;
        (uint256 a, uint256 b) = _withdrawShareOne(BASE, lower, upper, shares, supply, pay1);
        (uint256 c, uint256 d) = _withdrawShareOne(LIMIT, limitLower, limitUpper, shares, supply, pay1);
        (paid, booked) = (paid + a + c, booked + b + d);
        if (paid < minPaid) revert Slippage();
        heldOf[msg.sender][!pay1] += booked;
        _pay(pay1 ? token1 : token0, to, paid, native);
        emit WithdrawOne(msg.sender, to, shares, pay1, paid, booked);
    }

    /// @notice Pay out what withdrawOne() booked for the caller. If part of it is still in the pool, call fetchHeld().
    function claimHeld(bool one, address to, bool native) external nonReentrant returns (uint256 amount) {
        amount = heldOf[msg.sender][one];
        uint256 here = one ? held1 : held0;
        if (amount > here) amount = here;
        if (amount == 0) revert NotNeeded();
        heldOf[msg.sender][one] -= amount;
        if (one) held1 -= amount; else held0 -= amount;
        _pay(one ? token1 : token0, to, amount, native);
        emit HeldClaimed(msg.sender, to, one, amount);
    }

    /// @notice Bring booked amounts of one of the vault's positions, current or past, from the pool. Anyone may call it;
    ///         whatever collects that position's fees does the same.
    function fetchHeld(uint256 index, int24 l, int24 u, bool one) external nonReentrant {
        Waiting storage w = waiting[_key(index, l, u)];
        if (one) {
            (, uint128 c) = pool.collect(address(this), index, l, u, 0, w.amount1);
            (w.amount1, held1) = (w.amount1 - c, held1 + c);
        } else {
            (uint128 c,) = pool.collect(address(this), index, l, u, w.amount0, 0);
            (w.amount0, held0) = (w.amount0 - c, held0 + c);
        }
    }

    /// @dev like _withdrawShare, but only the paid token leaves the pool
    function _withdrawShareOne(uint256 index, int24 l, int24 u, uint256 shares, uint256 supply, bool pay1)
        internal returns (uint256 out, uint256 left)
    {
        uint128 part = uint128(FullMath.mulDiv(_liq(index, l, u), shares, supply));
        if (part == 0) return (0, 0);
        Waiting storage w = waiting[_key(index, l, u)];
        uint256 p; uint256 c; uint256 k;
        if (pay1) {
            (left, p) = pool.burn(index, l, u, part);
            (, c) = pool.collect(address(this), index, l, u, 0, type(uint128).max);
            c -= w.amount1;
            (held1, w.amount1, w.amount0) = (held1 + w.amount1, 0, w.amount0 + uint128(left));
            k = _perf(c, p);
            owed1 += k;
            emit FeesEarned(0, c - p, 0, k);
        } else {
            (p, left) = pool.burn(index, l, u, part);
            (c,) = pool.collect(address(this), index, l, u, type(uint128).max, 0);
            c -= w.amount0;
            (held0, w.amount0, w.amount1) = (held0 + w.amount0, 0, w.amount1 + uint128(left));
            k = _perf(c, p);
            owed0 += k;
            emit FeesEarned(c - p, 0, k, 0);
        }
        out = p + FullMath.mulDiv(c - p - k, shares, supply);
    }

    function _perf(uint256 collected, uint256 principal) internal view returns (uint256) {
        return (collected - principal) * performanceFeeBps / 10_000;
    }

    /// @dev idle balance of a token that may fail in any way: limited gas, and one word of the answer is read. A
    ///      caller who gives too little gas for it has nothing left for the rest of withdrawOne().
    function _idleIfReadable(bool one) internal view returns (uint256 idle, bool known) {
        address t = one ? token1 : token0;
        bytes4 f = IERC20.balanceOf.selector;
        assembly ("memory-safe") {
            mstore(0, f)
            mstore(4, address())
            known := and(gt(returndatasize(), 31), staticcall(100000, t, 0, 36, 0, 32))
            if known { idle := mload(0) }
        }
        uint256 taken = one ? owed1 + held1 : owed0 + held0;
        idle = idle > taken ? idle - taken : 0;
    }
}
