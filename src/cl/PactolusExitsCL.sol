// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "../lib/FullMath.sol";
import {TickMath} from "../lib/TickMath.sol";
import {IERC20} from "../interfaces/IUniswapV3.sol";
import {IRamsesV3Pool, IWrappedNative} from "./IRamsesV3.sol";

/// @dev the parts of PactolusVaultCL this contract uses
interface IVaultForExits {
    function pool() external view returns (IRamsesV3Pool);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function paused() external view returns (bool);
    function refSqrtPriceX96() external view returns (uint160);
    function refUpdatedAt() external view returns (uint64);
    function params() external view returns (
        uint32 maxRefAge, uint16 maxDeviationBps, uint16, uint32, uint16, uint16, uint16, uint32
    );
    function keeper() external view returns (address);
    function totalSupply() external view returns (uint256);
    function getTotalAmounts() external view returns (uint256, uint256);
    function withdraw(uint256 shares, uint256 min0, uint256 min1, address to, bool native) external returns (uint256, uint256);
    function transfer(address to, uint256 v) external returns (bool);
    function transferFrom(address from, address to, uint256 v) external returns (bool);
}

/// @dev the parts of PactolusFactoryCL this contract uses
interface IFactoryForExits {
    function vaults(uint256 i) external view returns (address);
    function vaultCount() external view returns (uint256);
    function wrappedNative() external view returns (address);
}

/// @title PactolusExitsCL
/// @notice Stop-loss / take-profit for shares of PactolusVaultCL vaults. The sister of PactolusExitsV9, with the same
///         orders and the same rules. You park shares here with a lower and/or upper price; once the price has been past
///         one of them, the shares are withdrawn, the other token is swapped into the token you chose in the vault's own
///         pool, and everything is sent to you. Cancel any time to get the shares back: cancelling needs no price, no
///         keeper, no open pool, no particular pool fee and no unpaused vault. It calls nothing but the vault's
///         share transfer.
///
///         No owner, no settings. The factory whose vaults are accepted and the confirmer (below) are fixed at
///         deployment; vaults of a later factory, or another confirmer, need a new deployment of this contract.
///
///         TWO KEYS. Selling needs the vault's keeper and the confirmer, two keys that must be kept on different
///         machines. The keeper arms and fires. The confirmer watches the market on its own and says yes to one
///         particular arm; that is all it can do. It cannot arm, fire, cancel or change an order, or move anything.
///
///         When an order triggers
///         - The vault's keeper reference price must be past the line. It can only step toward the pool price by a
///           small amount per interval, and stays close to the pool's 30-minute average, so one push decides nothing.
///         - This contract's own slow price for the vault (`marks`) must be past the line too. It follows the
///           reference by at most MARK_RATE per hour, the speed of a reference with the default vault settings, also
///           if the vault's owner allows faster steps. Time without updates earns at most MARK_CREDIT of movement.
///           Anyone may update it (follow).
///         - The vault is not paused.
///         - Only the vault's keeper can arm, disarm and fire.
///           Fire needs the order's own `delay` since arm; an arm not fired within FIRE_WINDOW after that expires.
///         - Fire needs the confirmer's yes to this arm and this line, not older than CONFIRM_TTL. A new arm, an update,
///           a disarm or a cancel makes an earlier yes worthless.
///         - At fire the pool must be within the vault's deviation band of the reference and not worse than it by
///           more than FIRE_BAND_BPS in the exit's direction.
///
///         What you get
///         - What is sold is sold at the reference price minus at most `maxCostBps`, everything included: price
///           movement and the pool's swap fee. Ramses can change that fee at any time, so it is read at the sale. While it
///           leaves no room within maxCostBps, nothing is sold and the shares stay parked.
///         - `minOutLower` / `minOutUpper`: the least amount of the chosen token the whole exit must deliver when the
///           lower / upper line triggers. Below it nothing happens and the shares stay parked. 0 = no such limit.
///         - What the pool cannot take within maxCostBps is sent to you unsold, in the same transaction, provided the
///           minimum above is met and at least MIN_SOLD_BPS of what had to be sold was sold. If less can be sold,
///           nothing happens and the shares stay parked, unless the unsold part is at most UNSOLD_BPS of the exit.
///         - The wrapped native token (WHYPE) is paid as it is, or, with `native`, unwrapped as native coin, as in the vault's
///           own withdraw. If your address does not take the native coin, you get the wrapped token instead.
///         - Parked shares stay ordinary shares: swap fees and sold rewards of the vault keep raising their value, and
///           you get that with the shares or in the exit. This contract collects nothing for itself or anybody else.
///           Rewards that are not yet sold at the exit stay with the vault, as in every withdrawal.
///
///         WHAT YOU TRUST. Please read this before parking shares.
///         - One of the two keys being honest. The keeper key alone, stolen or not, can walk the vault's reference price
///           to your line although the market never went there and arm your order, but not sell. The confirmer key alone
///           can do nothing. Whoever holds both can trigger your order at any time and sell for up to maxCostBps less
///           than a wrong price.
///         - The confirmer being online. While it is not, NO order sells, however far the price falls. The same is true
///           while the keeper is offline. If either key is lost for good, cancel and use another deployment.
///         - Gas. The keeper and the confirmer pay for every transaction of your order.
///         - After a true trigger the keeper chooses the moment within CONFIRM_TTL, and what is sold can cost up to
///           maxCostBps against a reference that is up to about 1% (and what it can move in that time) from the market.
///         - The vault's owner key. It can name another keeper, pause the vault (orders wait, cancel still works) and
///           change how fast the reference may move. It cannot take parked shares or change an order.
///         - Ramses. It sets the pool's swap fee: a fee above your cost limit stops the sale, not the cancelling.
///         - The minimum payout is the only protection that does not depend on any price, key or program. With both
///           minimums at 0 you rely on the two keys alone.
///         - A stop is not a guaranteed price. The reference moves in small steps and stays within the vault's
///           maxDeviationBps of the pool's 30-minute average. With the default settings (1.5%) an order does not sell
///           while the price falls faster than about 9% per hour, or right after a sudden drop: the exit comes once the
///           fall slows down, at the lower price of that moment, or not at all if that is below your minimum.
///         - In a pool with little outside liquidity prices are easier to move: use a minimum and a longer `delay`.
///         The contract holds no funds between transactions except the parked shares.
contract PactolusExitsCL {
    struct Order {
        address owner;
        address vault;
        uint256 shares;
        uint160 lowerSqrtPriceX96; // exit when the price (token1 per token0) is at or below this; 0 = off
        uint160 upperSqrtPriceX96; // exit when the price is at or above this; 0 = off
        bool toToken1;             // exit into token1 (true) or token0 (false)
        uint16 maxCostBps;         // most the sold part may cost against the reference, all in
        uint64 armedAt;
        uint32 delay;              // seconds the order must stay armed before it can fire
        uint112 minOutLower;       // least amount of the chosen token, when the lower line triggers
        uint112 minOutUpper;       // same, upper line
        uint32 arms;               // how often the order was armed: the number of the present arm
        uint8 armedSide;           // line of the present arm: 1 = lower, 2 = upper
        uint64 confirmedAt;        // when the confirmer said yes to the present arm; 0 = not yet
        bool native;               // pay the wrapped native token out as native coin
    }

    /// @dev this contract's own slow price of a vault
    struct Mark { uint160 sqrtPriceX96; uint64 at; }

    IFactoryForExits public immutable factory;         // fixed at deployment
    address public immutable wrappedNative;            // WHYPE
    address public immutable confirmer;               // the second key, fixed at deployment
    mapping(address => uint256) public minOrderValue;  // token => smallest order, fixed at deployment
    mapping(address => bool) public isVault;           // vaults of the factory, as far as read (see learn)
    uint256 public vaultsRead;
    Order[] public orders;
    mapping(address => uint256[]) internal _ordersOf;
    mapping(address => Mark) public marks;             // vault => slow price
    mapping(address => uint256) public openOrders;     // vault => orders not cancelled or fired

    uint32 public constant MIN_DELAY = 5 minutes;
    uint32 public constant MAX_DELAY = 1 days;
    uint32 public constant FIRE_WINDOW = 15 minutes; // an arm not fired within delay + this expires
    uint16 public constant FIRE_BAND_BPS = 50;       // at fire the pool may not be worse than the reference by more
                                                     // than this (sqrt price, ~1% in price) in the exit direction
    uint32 public constant CONFIRM_TTL = 5 minutes;  // a confirmation older than this no longer counts
    uint16 public constant MAX_COST_BPS = 1000;
    uint16 public constant MIN_SOLD_BPS = 2000;      // least part of the other token an exit must sell
    uint16 public constant UNSOLD_BPS = 100;         // or: most of the whole exit that may go out unsold
    uint256 public constant MARK_RATE = 0.15e18;     // price movement of a mark per hour: 15%, 0.5% in 2 minutes
    uint32 public constant MARK_CREDIT = 10 minutes; // most time one update can use: 2.5%
    uint256 private constant NATIVE_GAS = 100_000;   // for the owner's receive(): enough for wallets, no more
    uint256 private constant Q96 = 1 << 96;

    uint256 private _lock = 1;
    bytes32 private _expected;                         // hash of the swap that may call back right now

    event Placed(uint256 indexed id, address indexed owner, address indexed vault, uint256 shares);
    event Updated(uint256 indexed id);
    event Cancelled(uint256 indexed id);
    event Armed(uint256 indexed id, uint32 arm, bool lower);
    event Confirmed(uint256 indexed id, uint32 arm);
    event Disarmed(uint256 indexed id);
    event Fired(uint256 indexed id, address indexed owner, bool lower, uint256 amount0, uint256 amount1);
    event Marked(address indexed vault, uint160 sqrtPriceX96);

    error Locked();
    error NotOwner();
    error BadConfig();
    error BadOrder();
    error UnknownVault();
    error TooSmall();
    error AlreadyPast();
    error StaleReference();
    error NotTriggered();
    error StillTriggered();
    error NotArmed();
    error NotKeeper();
    error NotConfirmer();
    error NotConfirmed();
    error TooSoon();
    error PriceDeviation();
    error CostTooHigh();
    error TooLittleSold();
    error BelowMinimum();
    error BadCallback();
    error TransferFailed();

    modifier nonReentrant() {
        if (_lock != 1) revert Locked();
        _lock = 2;
        _;
        _lock = 1;
    }

    /// @param tokens / minValues smallest order, valued in that token. An order is large enough when it reaches the
    ///        minimum of either of its vault's tokens; vaults with neither listed have no minimum.
    /// @param _confirmer the second key. There is no way to replace it: whoever could, would hold both keys' power.
    constructor(IFactoryForExits _factory, address[] memory tokens, uint256[] memory minValues, address _confirmer) {
        if (tokens.length != minValues.length || _confirmer == address(0)) revert BadConfig();
        (factory, wrappedNative, confirmer) = (_factory, _factory.wrappedNative(), _confirmer);
        _factory.vaultCount();
        for (uint256 i; i < tokens.length; i++) minOrderValue[tokens[i]] = minValues[i];
    }

    /// @dev native coin only arrives from unwrapping
    receive() external payable { if (msg.sender != wrappedNative) revert BadCallback(); }

    // ------------------------------------------------------------------ owner of an order
    /// @notice Park `shares` of `vault` (approve them first). Needs a current reference near the pool price, and both
    ///         lines still ahead of the price.
    function place(
        address vault, uint256 shares, uint160 lowerSqrtP, uint160 upperSqrtP, bool toToken1, uint16 maxCostBps,
        uint112 minOutLower, uint112 minOutUpper, uint32 delay, bool native
    ) external nonReentrant returns (uint256 id) {
        if (!isVault[vault]) {
            learn(type(uint256).max);
            if (!isVault[vault]) revert UnknownVault();
        }
        if (shares == 0) revert BadOrder();
        IVaultForExits v = IVaultForExits(vault);
        // with no open order on the vault nobody depends on the old mark: start at the reference (checked in _check)
        if (openOrders[vault]++ == 0) marks[vault] = Mark(v.refSqrtPriceX96(), uint64(block.timestamp));
        _check(v, lowerSqrtP, upperSqrtP, maxCostBps, delay);
        _checkSize(v, shares);
        if (!v.transferFrom(msg.sender, address(this), shares)) revert TransferFailed();
        id = orders.length;
        orders.push(Order(msg.sender, vault, shares, lowerSqrtP, upperSqrtP, toToken1, maxCostBps, 0, delay, minOutLower, minOutUpper, 0, 0, 0, native));
        _ordersOf[msg.sender].push(id);
        emit Placed(id, msg.sender, vault, shares);
    }

    /// @notice Change everything but the shares. Disarms the order.
    function update(
        uint256 id, uint160 lowerSqrtP, uint160 upperSqrtP, bool toToken1, uint16 maxCostBps,
        uint112 minOutLower, uint112 minOutUpper, uint32 delay, bool native
    ) external nonReentrant {
        Order storage o = _own(id);
        _check(IVaultForExits(o.vault), lowerSqrtP, upperSqrtP, maxCostBps, delay);
        (o.lowerSqrtPriceX96, o.upperSqrtPriceX96, o.toToken1, o.maxCostBps) = (lowerSqrtP, upperSqrtP, toToken1, maxCostBps);
        _disarm(o);
        (o.delay, o.minOutLower, o.minOutUpper, o.native) = (delay, minOutLower, minOutUpper, native);
        emit Updated(id);
    }

    /// @notice Take the shares back, any time.
    function cancel(uint256 id) external nonReentrant {
        Order storage o = _own(id);
        uint256 s = o.shares;
        o.shares = 0;
        _disarm(o);
        openOrders[o.vault]--;
        if (!IVaultForExits(o.vault).transfer(o.owner, s)) revert TransferFailed();
        emit Cancelled(id);
    }

    // ------------------------------------------------------------------ anyone
    /// @notice Let the vault's mark follow its reference price. The keeper calls this while they differ.
    function follow(address vault) external nonReentrant returns (uint160) {
        if (openOrders[vault] == 0) revert BadOrder();
        return _follow(IVaultForExits(vault));
    }

    /// @return 0 = not triggered (or not allowed to act now), 1 = lower line, 2 = upper line
    function triggered(uint256 id) public view returns (uint8) {
        Order storage o = orders[id];
        if (o.shares == 0) return 0;
        IVaultForExits v = IVaultForExits(o.vault);
        if (_stale(v) || v.paused()) return 0;
        (uint160 lo, uint160 hi) = (o.lowerSqrtPriceX96, o.upperSqrtPriceX96);
        uint8 side = _side(v.refSqrtPriceX96(), lo, hi);
        return side == _side(markOf(address(v)), lo, hi) ? side : 0;
    }

    /// @notice The vault's mark as of now.
    function markOf(address vault) public view returns (uint160) {
        Mark memory m = marks[vault];
        IVaultForExits v = IVaultForExits(vault);
        if (_stale(v)) return m.sqrtPriceX96;
        uint160 ref = v.refSqrtPriceX96();
        uint256 dt = block.timestamp - m.at;
        uint256 x = MARK_RATE * (dt < MARK_CREDIT ? dt : MARK_CREDIT) / 1 hours;
        uint256 lo = uint256(m.sqrtPriceX96) * _isqrt((1e18 - x) * 1e18) / 1e18;
        uint256 hi = uint256(m.sqrtPriceX96) * _isqrt((1e18 + x) * 1e18) / 1e18;
        return ref < lo ? uint160(lo) : ref > hi ? uint160(hi) : ref;
    }

    /// @notice The factory if it made `vault`, else 0.
    function factoryOf(address vault) external view returns (address) {
        if (isVault[vault]) return address(factory);
        uint256 n = factory.vaultCount();
        for (uint256 i = vaultsRead; i < n; i++) if (factory.vaults(i) == vault) return address(factory);
        return address(0);
    }

    /// @notice Read up to `max` new vaults from the factory's list, which only ever grows. place() does it when needed.
    function learn(uint256 max) public {
        (uint256 i, uint256 n) = (vaultsRead, factory.vaultCount());
        if (n - i > max) n = i + max;
        for (; i < n; i++) isVault[factory.vaults(i)] = true;
        vaultsRead = n;
    }

    // ------------------------------------------------------------------ the confirmer
    /// @notice Say yes to arm number `arms[i]` of order `ids[i]`: the market really is past the line it was armed for.
    ///         Entries that are not that very arm any more are skipped. Calls no other contract. May be repeated.
    function confirm(uint256[] calldata ids, uint32[] calldata arms) external {
        if (msg.sender != confirmer) revert NotConfirmer();
        if (ids.length != arms.length) revert BadConfig();
        for (uint256 i; i < ids.length; i++) {
            if (ids[i] >= orders.length) continue;
            Order storage o = orders[ids[i]];
            if (!_live(o) || o.arms != arms[i]) continue;
            o.confirmedAt = uint64(block.timestamp);
            emit Confirmed(ids[i], arms[i]);
        }
    }

    // ------------------------------------------------------------------ the vault's keeper
    function arm(uint256 id) external nonReentrant {
        Order storage o = orders[id];
        _onlyKeeper(o);
        _follow(IVaultForExits(o.vault));
        uint8 side = triggered(id);
        if (side == 0 || (side == o.armedSide && _live(o))) revert NotTriggered();
        (o.armedAt, o.armedSide, o.confirmedAt) = (uint64(block.timestamp), side, 0);
        emit Armed(id, ++o.arms, side == 1);
    }

    function disarm(uint256 id) external nonReentrant {
        Order storage o = orders[id];
        _onlyKeeper(o);
        if (o.armedAt == 0) revert NotArmed();
        if (triggered(id) == o.armedSide && _live(o)) revert StillTriggered();
        _disarm(o);
        emit Disarmed(id);
    }

    function fire(uint256 id) external nonReentrant returns (uint256 out0, uint256 out1) {
        Order storage s = orders[id];
        _onlyKeeper(s);
        if (!_live(s)) revert NotArmed();
        if (block.timestamp < uint256(s.armedAt) + s.delay) revert TooSoon();
        if (s.confirmedAt == 0 || block.timestamp > uint256(s.confirmedAt) + CONFIRM_TTL) revert NotConfirmed();
        uint8 side = triggered(id);
        if (side == 0 || side != s.armedSide) revert NotTriggered();
        Order memory o = s;
        IVaultForExits v = IVaultForExits(o.vault);
        uint160 ref = v.refSqrtPriceX96();
        IRamsesV3Pool pl = v.pool();
        (address t0, address t1) = (v.token0(), v.token1());
        (uint160 pool,,,,,,) = pl.slot0();
        if (!_within(ref, pool, _band(v))) revert PriceDeviation();
        // and not pushed against the order: selling token0 (exit to token1) needs the pool not below the reference,
        // selling token1 needs it not above (within FIRE_BAND_BPS)
        if (o.toToken1 ? uint256(pool) * 10_000 < uint256(ref) * (10_000 - FIRE_BAND_BPS)
                       : uint256(pool) * 10_000 > uint256(ref) * (10_000 + FIRE_BAND_BPS)) revert PriceDeviation();

        s.shares = 0;
        _disarm(s);
        openOrders[o.vault]--;
        uint256 b0 = _bal(t0);
        uint256 b1 = _bal(t1);
        v.withdraw(o.shares, 0, 0, address(this), false);
        uint256 amountIn = o.toToken1 ? _bal(t0) - b0 : _bal(t1) - b1;
        if (amountIn > 0) {
            _sell(pl, o.toToken1, o.toToken1 ? t0 : t1, o.toToken1 ? t1 : t0, amountIn, ref, o.maxCostBps);
            uint256 left = o.toToken1 ? _bal(t0) - b0 : _bal(t1) - b1;
            // a real part of it was sold, or what is left is small next to the whole exit
            if (left * 10_000 > amountIn * (10_000 - MIN_SOLD_BPS)) {
                uint256 have = o.toToken1 ? _bal(t1) - b1 : _bal(t0) - b0;
                if (_value(left, ref, o.toToken1) * (10_000 - UNSOLD_BPS) > have * UNSOLD_BPS) revert TooLittleSold();
            }
        }
        out0 = _bal(t0) - b0;
        out1 = _bal(t1) - b1;
        if ((o.toToken1 ? out1 : out0) < (side == 1 ? o.minOutLower : o.minOutUpper)) revert BelowMinimum();
        _pay(t0, o.owner, out0, o.native);
        _pay(t1, o.owner, out1, o.native);
        emit Fired(id, o.owner, side == 1, out0, out1);
    }

    // ------------------------------------------------------------------ views
    function orderCount() external view returns (uint256) { return orders.length; }
    function ordersOf(address owner_) external view returns (uint256[] memory) { return _ordersOf[owner_]; }

    // ------------------------------------------------------------------ swap
    /// @dev Sell up to `amountIn`. The price limit leaves room for the pool's fee of this moment, so what fills up to it
    ///      still meets the cost limit; the callback checks that. A swap the pool or the callback refuses sells nothing.
    function _sell(IRamsesV3Pool pl, bool zeroForOne, address tokenIn, address tokenOut, uint256 amountIn, uint160 ref, uint16 costBps)
        internal
    {
        uint256 cost = uint256(costBps) * 1e14;
        uint256 fee = uint256(pl.fee()) * 1e12;
        uint256 x = cost > fee ? cost - fee : 0;
        uint256 lim = uint256(ref) * _isqrt((zeroForOne ? 1e18 - x : 1e18 + x) * 1e18) / 1e18;
        if (lim <= TickMath.MIN_SQRT_PRICE) lim = TickMath.MIN_SQRT_PRICE + 1;
        if (lim >= TickMath.MAX_SQRT_PRICE) lim = TickMath.MAX_SQRT_PRICE - 1;
        bytes memory data = abi.encode(address(pl), tokenIn, tokenOut, amountIn, _bal(tokenOut), ref, costBps);
        _expected = keccak256(data);
        try pl.swap(address(this), zeroForOne, int256(amountIn), uint160(lim), data) {} catch {}
        _expected = 0;
    }

    /// @dev The pool has sent the other token and asks for its payment, once per swap. Nothing else is ever sent to a pool.
    function uniswapV3SwapCallback(int256 delta0, int256 delta1, bytes calldata data) external {
        if (keccak256(data) != _expected) revert BadCallback();
        _expected = 0;
        (address pl, address tokenIn, address tokenOut, uint256 max, uint256 had, uint160 ref, uint16 costBps) =
            abi.decode(data, (address, address, address, uint256, uint256, uint160, uint16));
        bool zeroForOne = tokenIn < tokenOut;
        int256 owed = zeroForOne ? delta0 : delta1;
        if (msg.sender != pl || owed <= 0 || uint256(owed) > max) revert BadCallback();
        // what counts is what arrived: at least the reference value of the sold part minus the cost limit
        uint256 got = _bal(tokenOut) - had;
        if (got == 0 || got < _value(uint256(owed), ref, zeroForOne) * (10_000 - costBps) / 10_000) revert CostTooHigh();
        _send(tokenIn, pl, uint256(owed));
    }

    // ------------------------------------------------------------------ internals
    function _own(uint256 id) internal view returns (Order storage o) {
        o = orders[id];
        if (o.owner != msg.sender) revert NotOwner();
        if (o.shares == 0) revert BadOrder();
    }

    function _onlyKeeper(Order storage o) internal view {
        // a vault whose owner names the confirmer as keeper would leave both roles to one key: no exits there
        if (msg.sender != IVaultForExits(o.vault).keeper() || msg.sender == confirmer) revert NotKeeper();
    }

    /// @dev armed, and not run out yet
    function _live(Order storage o) internal view returns (bool) {
        return o.armedAt != 0 && block.timestamp <= uint256(o.armedAt) + o.delay + FIRE_WINDOW;
    }

    function _disarm(Order storage o) internal { (o.armedAt, o.armedSide, o.confirmedAt) = (0, 0, 0); }

    function _stale(IVaultForExits v) internal view returns (bool) {
        (uint32 maxRefAge,,,,,,,) = v.params();
        return block.timestamp > uint256(v.refUpdatedAt()) + maxRefAge;
    }

    function _band(IVaultForExits v) internal view returns (uint16 maxDeviationBps) { (, maxDeviationBps,,,,,,) = v.params(); }

    function _follow(IVaultForExits v) internal returns (uint160 p) {
        p = markOf(address(v));
        if (_stale(v)) return p;
        marks[address(v)] = Mark(p, uint64(block.timestamp));
        emit Marked(address(v), p);
    }

    function _side(uint160 p, uint160 lo, uint160 hi) internal pure returns (uint8) {
        if (lo != 0 && p <= lo) return 1;
        if (hi != 0 && p >= hi) return 2;
        return 0;
    }

    /// @dev order settings, a trustworthy price to start from, and lines not reached yet by reference or mark
    function _check(IVaultForExits v, uint160 lo, uint160 hi, uint16 costBps, uint32 delay) internal {
        if ((lo == 0 && hi == 0) || (lo != 0 && hi != 0 && lo >= hi) || costBps > MAX_COST_BPS
            || delay < MIN_DELAY || delay > MAX_DELAY) revert BadOrder();
        if (_stale(v)) revert StaleReference();
        uint160 ref = v.refSqrtPriceX96();
        IRamsesV3Pool pl = v.pool();
        (uint160 pool,,,,,,) = pl.slot0();
        if (!_within(ref, pool, _band(v))) revert PriceDeviation();
        if (uint256(costBps) * 100 <= pl.fee()) revert CostTooHigh(); // could not sell now
        if (_side(ref, lo, hi) != 0 || _side(_follow(v), lo, hi) != 0) revert AlreadyPast();
    }

    function _checkSize(IVaultForExits v, uint256 shares) internal view {
        (address c0, address c1) = (v.token0(), v.token1());
        (uint256 m0, uint256 m1) = (minOrderValue[c0], minOrderValue[c1]);
        if (m0 == 0 && m1 == 0) return;
        (uint256 a0, uint256 a1) = v.getTotalAmounts();
        uint256 supply = v.totalSupply();
        (a0, a1) = (FullMath.mulDiv(a0, shares, supply), FullMath.mulDiv(a1, shares, supply));
        uint160 p = v.refSqrtPriceX96();
        if (m0 != 0 && a0 + _value(a1, p, false) >= m0) return;
        if (m1 != 0 && a1 + _value(a0, p, true) >= m1) return;
        revert TooSmall();
    }

    function _within(uint160 a, uint160 b, uint16 bps) internal pure returns (bool) {
        uint256 r = FullMath.mulDiv(b, Q96, a);
        if (r > 2 * Q96) return false;
        r = FullMath.mulDiv(r, r, Q96);
        uint256 dev = Q96 * bps / 10_000;
        return r <= Q96 + dev && r >= Q96 - dev;
    }

    /// @dev `a` of one token in the other, at sqrt price `p`: token0 in token1 if `zero`, else token1 in token0
    function _value(uint256 a, uint160 p, bool zero) internal pure returns (uint256) {
        return zero ? FullMath.mulDiv(FullMath.mulDiv(a, p, Q96), p, Q96) : FullMath.mulDiv(FullMath.mulDiv(a, Q96, p), Q96, p);
    }

    function _isqrt(uint256 y) internal pure returns (uint256 z) {
        if (y < 4) return y == 0 ? 0 : 1;
        z = y;
        uint256 x = y / 2 + 1;
        while (x < z) { z = x; x = (y / x + x) / 2; }
    }

    function _bal(address t) internal view returns (uint256) { return IERC20(t).balanceOf(address(this)); }

    /// @dev native coin on request; if it is not taken, the same amount as wrapped token
    function _pay(address t, address to, uint256 v, bool native) internal {
        if (v == 0) return;
        if (native && t == wrappedNative) {
            IWrappedNative(t).withdraw(v);
            (bool ok,) = to.call{value: v, gas: NATIVE_GAS}("");
            if (ok) return;
            IWrappedNative(t).deposit{value: v}();
        }
        _send(t, to, v);
    }

    function _send(address t, address to, uint256 v) internal {
        (bool ok, bytes memory r) = t.call(abi.encodeCall(IERC20.transfer, (to, v)));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }
}
