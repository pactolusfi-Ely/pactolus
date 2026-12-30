// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "./lib/FullMath.sol";
import {TickMath} from "./lib/TickMath.sol";
import {IERC20} from "./interfaces/IUniswapV3.sol";
import {PoolKey, SwapParams, IPoolManager, IUnlockCallback, IStateView} from "./interfaces/IUniswapV4.sol";

/// @dev the parts of a Pactolus two-sided vault (V8, V9, Nest) this contract uses
interface IPactolusVault {
    function currency0() external view returns (address);
    function currency1() external view returns (address);
    function fee() external view returns (uint24);
    function tickSpacing() external view returns (int24);
    function hooks() external view returns (address);
    function poolId() external view returns (bytes32);
    function paused() external view returns (bool);
    function refSqrtPriceX96() external view returns (uint160);
    function refUpdatedAt() external view returns (uint64);
    function maxRefAge() external view returns (uint32);
    function maxDeviationBps() external view returns (uint16);
    function keeper() external view returns (address);
    function totalSupply() external view returns (uint256);
    function getTotalAmounts() external view returns (uint256, uint256);
    function withdraw(uint256 shares, uint256 amount0Min, uint256 amount1Min, address to)
        external returns (uint256, uint256);
    function transfer(address to, uint256 v) external returns (bool);
    function transferFrom(address from, address to, uint256 v) external returns (bool);
}

interface IPactolusVaultFactory {
    function creatorOf(address vault) external view returns (address);
    function keeper() external view returns (address);
    function hookChanged(address vault) external view returns (bool); // Nest factories only
    function swapFeeOf(address vault) external view returns (uint256); // Nest and community factories: hooks that charge
}

/// @title PactolusExitsV9
/// @notice Stop-loss / take-profit for Pactolus vault shares. You park shares here with a lower and/or upper price;
///         once the price has been past one of them, the shares are withdrawn, the other token is swapped into the
///         token you chose, and everything is sent to you. Cancel any time to get the shares back: cancelling needs
///         no price, no keeper, no open pool and no unpaused vault.
///
///         No owner, no settings. The factories whose vaults are accepted and the confirmer (below) are fixed at
///         deployment; vaults of a later factory, or another confirmer, need a new deployment of this contract.
///
///         TWO KEYS. Selling needs the vault's keeper and the confirmer, two keys that must be kept on different
///         machines. The keeper arms and fires. The confirmer watches the market on its own and says yes to one
///         particular arm, for a range of prices around that market; that is all it can do. It cannot arm, fire, cancel
///         or change an order, or move anything.
///
///         Which vaults. Only those for which the confirmer has said, once per vault, that it has a price from outside
///         the vault's pool (setOutsidePrice). Elsewhere both keys could only look at the pool itself, and whoever holds
///         that pool would decide the sale. Cancelling never asks for this.
///
///         When an order triggers
///         - The vault's keeper reference price must be past the line. It can only step toward the pool price by a
///           small amount per interval, so one push of the pool decides nothing.
///         - This contract's own slow price for the vault (`marks`) must be past the line too. It follows the
///           reference by at most MARK_RATE per hour. That is half of what a reference can do with the default vault
///           settings (0.5% a minute), so in a fast move, up or down, an order also waits for this price. Time
///           without updates earns at most MARK_CREDIT of movement. Anyone may update it (follow).
///         - The vault is not paused and, for Nest vaults, its hook still runs an approved implementation.
///         - Only the vault's keeper can arm, disarm and fire.
///           Fire needs the order's own `delay` since arm; an arm not fired within FIRE_WINDOW after that expires.
///         - Fire needs the confirmer's yes to this arm and this line, not older than CONFIRM_TTL, and a reference within
///           the lowest and highest price the confirmer gave with it. A new arm, an update, a disarm or a cancel makes an
///           earlier yes worthless.
///         - At fire the pool must be within the vault's deviation band of the reference and not worse than it by
///           more than FIRE_BAND_BPS in the exit's direction.
///
///         What you get
///         - What is sold is sold at the reference price minus at most `maxCostBps`, everything included: price
///           movement, pool fee and hook tax.
///         - `minOutLower` / `minOutUpper`: the least amount of the chosen token the whole exit must deliver when the
///           lower / upper line triggers. Below it nothing happens and the shares stay parked. 0 = no such limit.
///         - What the pool cannot take within maxCostBps is sent to you unsold, in the same transaction, provided the
///           minimum above is met and at least MIN_SOLD_BPS of what had to be sold was sold. If less can be sold,
///           nothing happens and the shares stay parked, unless the unsold part is at most UNSOLD_BPS of the exit.
///         - On a pool whose hook takes a fee or refuses to stop at a price limit, the whole amount is tried, then a half,
///           then a quarter. The first that fits ends the order, although a little more might have fitted too. A minimum
///           keeps such an order open instead.
///
///         WHAT YOU TRUST. Please read this before parking shares.
///         - One of the two keys being honest. The keeper key alone, stolen or not, can walk the vault's reference price
///           to your line although the market never went there and arm your order, but not sell. After the market did go
///           there it can sell only at a reference inside the confirmer's range. The confirmer key alone
///           can do nothing. Whoever holds both can trigger your order at any time and sell for up to maxCostBps less
///           than a wrong price.
///         - The confirmer being online. While it is not, NO order sells, however far the price falls. The same is true
///           while the keeper is offline. If either key is lost for good, cancel and use another deployment.
///         - Gas. The keeper and the confirmer pay for every transaction of your order. For vaults that are not official
///           Pactolus vaults they spend a limited amount per day, shared by all such vaults. When it is used up, or the
///           keeper's balance is down to its reserve, orders there wait and do not sell until there is room again.
///         - After a true trigger the keeper chooses the moment within CONFIRM_TTL, and what is sold can cost up to
///           maxCostBps against a reference anywhere in the range the confirmer gave: how far that may be from the
///           market is up to the confirmer's program, not to this contract. When the market has gone on in the order's
///           favour and the reference is late, somebody can push the pool back to it for the moment of the sale: only a
///           narrow range from the confirmer, or a minimum, keeps the order from selling at that old price.
///         - The vault's owner key. It can name another keeper, pause the vault (orders wait, cancel still works) and
///           change how fast the reference may move. It cannot take parked shares or change an order.
///           A community vault has no such key: its factory's admin can only take its keeper away, which stops its
///           orders until another is named.
///         - The minimum payout is the only protection that does not depend on any price, key or program. With both
///           minimums at 0 you rely on the two keys alone.
///         - A stop is not a guaranteed price. The reference moves in small steps, so in a fall faster than about 12%
///           per hour, or after a sudden drop, the exit comes later and at the lower price of that moment, or not at
///           all if that is below your minimum.
///         - In a pool with little outside liquidity prices are easier to move: use a minimum and a longer `delay`.
///         The contract holds no funds between transactions except the parked shares.
contract PactolusExitsV9 is IUnlockCallback {
    struct Order {
        address owner;
        address vault;
        uint256 shares;
        uint160 lowerSqrtPriceX96; // exit when the price (token1 per token0) is at or below this; 0 = off
        uint160 upperSqrtPriceX96; // exit when the price is at or above this; 0 = off
        bool toToken1;             // exit into currency1 (true) or currency0 (false)
        uint16 maxCostBps;         // most the sold part may cost against the reference, all in
        uint64 armedAt;
        uint32 delay;              // seconds the order must stay armed before it can fire
        uint112 minOutLower;       // least amount of the chosen token, when the lower line triggers
        uint112 minOutUpper;       // same, upper line
        uint32 arms;               // how often the order was armed: the number of the present arm
        uint8 armedSide;           // line of the present arm: 1 = lower, 2 = upper
        uint64 confirmedAt;        // when the confirmer said yes to the present arm; 0 = not yet
    }

    /// @dev this contract's own slow price of a vault
    struct Mark { uint160 sqrtPriceX96; uint64 at; }

    /// @dev the references a confirmation holds for, both ends included (sqrt prices of the vault's pool)
    struct Range { uint160 lowest; uint160 highest; }

    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    address public immutable confirmer;               // the second key, fixed at deployment
    address[] public factories;                        // fixed at deployment
    mapping(address => uint256) public minOrderValue;  // currency => smallest order, fixed at deployment
    Order[] public orders;
    mapping(address => uint256[]) internal _ordersOf;
    mapping(uint256 => Range) public confirmedRange;   // order => where its present confirmation holds
    mapping(address => bool) public outsidePrice;      // vault => the confirmer has a price from outside its pool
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
    uint256 private constant FULL_GAS = 15_000_000; // a sale that needs more than this may be made smaller
    uint256 private constant Q96 = 1 << 96;

    uint256 private _lock = 1;
    bool private _inUnlock;

    event Placed(uint256 indexed id, address indexed owner, address indexed vault, uint256 shares);
    event Updated(uint256 indexed id);
    event Cancelled(uint256 indexed id);
    event Armed(uint256 indexed id, uint32 arm, bool lower);
    event Confirmed(uint256 indexed id, uint32 arm, uint160 lowest, uint160 highest);
    event OutsidePrice(address indexed vault, bool on);
    event Disarmed(uint256 indexed id);
    event Fired(uint256 indexed id, address indexed owner, bool lower, uint256 amount0, uint256 amount1);
    event Marked(address indexed vault, uint160 sqrtPriceX96);

    error Locked();
    error NotOwner();
    error BadConfig();
    error BadOrder();
    error UnknownVault();
    error NoOutsidePrice();
    error VaultBusy();
    error TooSmall();
    error AlreadyPast();
    error StaleReference();
    error NotTriggered();
    error StillTriggered();
    error NotArmed();
    error NotKeeper();
    error NotConfirmer();
    error NotConfirmed();
    error OutsideConfirmed();
    error TooSoon();
    error PriceDeviation();
    error CostTooHigh();
    error TooLittleSold();
    error BelowMinimum();
    error MoreGas();
    error BadCallback();
    error TransferFailed();

    modifier nonReentrant() {
        if (_lock != 1) revert Locked();
        _lock = 2;
        _;
        _lock = 1;
    }

    /// @param _factories vault factories whose vaults are accepted (each has creatorOf)
    /// @param currencies / minValues smallest order, valued in that currency. An order is large enough when it reaches
    ///        the minimum of either of its vault's currencies; vaults with neither listed have no minimum.
    /// @param _confirmer the second key. There is no way to replace it: whoever could, would hold both keys' power.
    constructor(
        IPoolManager pm, IStateView sv, address[] memory _factories, address[] memory currencies, uint256[] memory minValues,
        address _confirmer
    ) {
        if (_factories.length == 0 || _factories.length > 10 || currencies.length != minValues.length
            || _confirmer == address(0)) revert BadConfig();
        for (uint256 i; i < _factories.length; i++) {
            IPactolusVaultFactory f = IPactolusVaultFactory(_factories[i]);
            if (f.creatorOf(address(0)) != address(0) || f.keeper() == _confirmer) revert BadConfig();
        }
        (poolManager, stateView, factories, confirmer) = (pm, sv, _factories, _confirmer);
        for (uint256 i; i < currencies.length; i++) minOrderValue[currencies[i]] = minValues[i];
    }

    receive() external payable {}

    // ------------------------------------------------------------------ owner of an order
    /// @notice Park `shares` of `vault` (approve them first). Needs a vault the confirmer has an outside price for, a
    ///         current reference near the pool price, and both lines still ahead of the price.
    ///         `maxCostBps` must be above the pool's fee, the hook's included where the factory reports it (on Nest pools
    ///         the most the hook may charge).
    function place(
        address vault, uint256 shares, uint160 lowerSqrtP, uint160 upperSqrtP, bool toToken1, uint16 maxCostBps,
        uint112 minOutLower, uint112 minOutUpper, uint32 delay
    ) external nonReentrant returns (uint256 id) {
        if (factoryOf(vault) == address(0)) revert UnknownVault();
        if (shares == 0) revert BadOrder();
        IPactolusVault v = IPactolusVault(vault);
        // with no open order on the vault nobody depends on the old mark: start at the reference (checked in _check)
        if (openOrders[vault]++ == 0) marks[vault] = Mark(v.refSqrtPriceX96(), uint64(block.timestamp));
        _check(v, lowerSqrtP, upperSqrtP, toToken1, maxCostBps, delay);
        _checkSize(v, shares);
        if (!v.transferFrom(msg.sender, address(this), shares)) revert TransferFailed();
        id = orders.length;
        orders.push(Order(msg.sender, vault, shares, lowerSqrtP, upperSqrtP, toToken1, maxCostBps, 0, delay, minOutLower, minOutUpper, 0, 0, 0));
        _ordersOf[msg.sender].push(id);
        emit Placed(id, msg.sender, vault, shares);
    }

    /// @notice Change everything but the shares. Disarms the order.
    function update(
        uint256 id, uint160 lowerSqrtP, uint160 upperSqrtP, bool toToken1, uint16 maxCostBps,
        uint112 minOutLower, uint112 minOutUpper, uint32 delay
    ) external nonReentrant {
        Order storage o = _own(id);
        _check(IPactolusVault(o.vault), lowerSqrtP, upperSqrtP, toToken1, maxCostBps, delay);
        (o.lowerSqrtPriceX96, o.upperSqrtPriceX96, o.toToken1, o.maxCostBps) = (lowerSqrtP, upperSqrtP, toToken1, maxCostBps);
        _disarm(id);
        (o.delay, o.minOutLower, o.minOutUpper) = (delay, minOutLower, minOutUpper);
        emit Updated(id);
    }

    /// @notice Take the shares back, any time.
    function cancel(uint256 id) external nonReentrant {
        Order storage o = _own(id);
        uint256 s = o.shares;
        o.shares = 0;
        _disarm(id);
        openOrders[o.vault]--;
        if (!IPactolusVault(o.vault).transfer(o.owner, s)) revert TransferFailed();
        emit Cancelled(id);
    }

    // ------------------------------------------------------------------ anyone
    /// @notice Let the vault's mark follow its reference price. The keeper calls this while they differ.
    function follow(address vault) external nonReentrant returns (uint160) {
        if (openOrders[vault] == 0) revert BadOrder();
        return _follow(IPactolusVault(vault));
    }

    /// @return 0 = not triggered (or not allowed to act now), 1 = lower line, 2 = upper line
    function triggered(uint256 id) public view returns (uint8) {
        Order storage o = orders[id];
        if (o.shares == 0) return 0;
        IPactolusVault v = IPactolusVault(o.vault);
        if (_stale(v) || v.paused() || _hookChanged(address(v))) return 0;
        (uint160 lo, uint160 hi) = (o.lowerSqrtPriceX96, o.upperSqrtPriceX96);
        uint8 side = _side(v.refSqrtPriceX96(), lo, hi);
        return side == _side(markOf(address(v)), lo, hi) ? side : 0;
    }

    /// @notice The vault's mark as of now.
    function markOf(address vault) public view returns (uint160) {
        Mark memory m = marks[vault];
        IPactolusVault v = IPactolusVault(vault);
        if (_stale(v)) return m.sqrtPriceX96;
        uint160 ref = v.refSqrtPriceX96();
        uint256 dt = block.timestamp - m.at;
        uint256 x = MARK_RATE * (dt < MARK_CREDIT ? dt : MARK_CREDIT) / 1 hours;
        uint256 lo = uint256(m.sqrtPriceX96) * _isqrt((1e18 - x) * 1e18) / 1e18;
        uint256 hi = uint256(m.sqrtPriceX96) * _isqrt((1e18 + x) * 1e18) / 1e18;
        return ref < lo ? uint160(lo) : ref > hi ? uint160(hi) : ref;
    }

    /// @notice The accepted factory that made `vault`, or 0.
    function factoryOf(address vault) public view returns (address) {
        for (uint256 i; i < factories.length; i++) {
            if (IPactolusVaultFactory(factories[i]).creatorOf(vault) != address(0)) return factories[i];
        }
        return address(0);
    }

    // ------------------------------------------------------------------ the confirmer
    /// @notice Say for which vaults the confirmer has a price from outside the pool. Only there orders can be placed or
    ///         changed. Taking it back leaves placed orders as they are: they sell only with a confirmation, and can be
    ///         cancelled.
    function setOutsidePrice(address[] calldata vaults, bool on) external {
        if (msg.sender != confirmer) revert NotConfirmer();
        for (uint256 i; i < vaults.length; i++) {
            outsidePrice[vaults[i]] = on;
            emit OutsidePrice(vaults[i], on);
        }
    }

    /// @notice Say yes to arm number `arms[i]` of order `ids[i]`: the market really is past the line it was armed for.
    ///         It may sell while the vault's reference is from `lowest[i]` to `highest[i]`: the confirmer takes them from
    ///         its own market, with room for what that can move within CONFIRM_TTL, never from the vault or its pool.
    ///         Entries that are not that very arm any more are skipped. Calls no other contract. May be repeated: the
    ///         last range counts.
    function confirm(uint256[] calldata ids, uint32[] calldata arms, uint160[] calldata lowest, uint160[] calldata highest) external {
        if (msg.sender != confirmer) revert NotConfirmer();
        if (ids.length != arms.length || ids.length != lowest.length || ids.length != highest.length) revert BadConfig();
        for (uint256 i; i < ids.length; i++) {
            if (lowest[i] == 0 || lowest[i] > highest[i]) revert BadConfig();
            if (ids[i] >= orders.length) continue;
            Order storage o = orders[ids[i]];
            if (!_live(o) || o.arms != arms[i]) continue;
            o.confirmedAt = uint64(block.timestamp);
            confirmedRange[ids[i]] = Range(lowest[i], highest[i]);
            emit Confirmed(ids[i], arms[i], lowest[i], highest[i]);
        }
    }

    // ------------------------------------------------------------------ the vault's keeper
    function arm(uint256 id) external nonReentrant {
        Order storage o = orders[id];
        _onlyKeeper(o);
        _follow(IPactolusVault(o.vault));
        uint8 side = triggered(id);
        if (side == 0 || (side == o.armedSide && _live(o))) revert NotTriggered();
        _disarm(id); // what was confirmed before does not count
        (o.armedAt, o.armedSide) = (uint64(block.timestamp), side);
        emit Armed(id, ++o.arms, side == 1);
    }

    function disarm(uint256 id) external nonReentrant {
        Order storage o = orders[id];
        _onlyKeeper(o);
        if (o.armedAt == 0) revert NotArmed();
        if (triggered(id) == o.armedSide && _live(o)) revert StillTriggered();
        _disarm(id);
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
        IPactolusVault v = IPactolusVault(o.vault);
        uint160 ref = v.refSqrtPriceX96();
        Range memory ok = confirmedRange[id];
        if (ref < ok.lowest || ref > ok.highest) revert OutsideConfirmed();
        PoolKey memory key = PoolKey(v.currency0(), v.currency1(), v.fee(), v.tickSpacing(), v.hooks());
        bytes32 pid = keccak256(abi.encode(key));
        if (pid != v.poolId()) revert BadCallback();
        (uint160 pool,, uint24 protocolFee, uint24 lpFee) = stateView.getSlot0(pid);
        if (!_within(ref, pool, v.maxDeviationBps())) revert PriceDeviation();
        // and not pushed against the order: selling token0 (exit to token1) needs the pool not below the reference,
        // selling token1 needs it not above (within FIRE_BAND_BPS)
        if (o.toToken1 ? uint256(pool) * 10_000 < uint256(ref) * (10_000 - FIRE_BAND_BPS)
                       : uint256(pool) * 10_000 > uint256(ref) * (10_000 + FIRE_BAND_BPS)) revert PriceDeviation();

        s.shares = 0;
        _disarm(id);
        openOrders[o.vault]--;
        uint256 b0 = _bal(key.currency0);
        uint256 b1 = _bal(key.currency1);
        v.withdraw(o.shares, 0, 0, address(this));
        uint256 amountIn = o.toToken1 ? _bal(key.currency0) - b0 : _bal(key.currency1) - b1;
        if (amountIn > 0) {
            _sell(key, o.toToken1, amountIn, ref, o.maxCostBps, _poolFee(protocolFee, lpFee, o.toToken1));
            uint256 left = o.toToken1 ? _bal(key.currency0) - b0 : _bal(key.currency1) - b1;
            // a real part of it was sold, or what is left is small next to the whole exit
            if (left * 10_000 > amountIn * (10_000 - MIN_SOLD_BPS)) {
                uint256 have = o.toToken1 ? _bal(key.currency1) - b1 : _bal(key.currency0) - b0;
                if (_valueUp(left * (10_000 - UNSOLD_BPS), ref, o.toToken1, UNSOLD_BPS) > have) revert TooLittleSold();
            }
        }
        out0 = _bal(key.currency0) - b0;
        out1 = _bal(key.currency1) - b1;
        if ((o.toToken1 ? out1 : out0) < (side == 1 ? o.minOutLower : o.minOutUpper)) revert BelowMinimum();
        if (out0 > 0) _send(key.currency0, o.owner, out0);
        if (out1 > 0) _send(key.currency1, o.owner, out1);
        emit Fired(id, o.owner, side == 1, out0, out1);
    }

    // ------------------------------------------------------------------ views
    function orderCount() external view returns (uint256) { return orders.length; }
    function ordersOf(address owner_) external view returns (uint256[] memory) { return _ordersOf[owner_]; }
    function allFactories() external view returns (address[] memory) { return factories; }

    // ------------------------------------------------------------------ swap
    /// @dev Sell up to `amountIn`. The price limit leaves room for the pool fee, so what fills up to it still meets
    ///      the cost limit; a hook that charges more, or refuses to stop at the limit, makes an attempt fail, and
    ///      half and a quarter are tried next (less would not be enough, see MIN_SOLD_BPS). An attempt that ran out of gas
    ///      says nothing about the pool: the order stays open for a call with more.
    function _sell(PoolKey memory key, bool zeroForOne, uint256 amountIn, uint160 ref, uint16 costBps, uint256 poolFee)
        internal
    {
        uint256 cost = uint256(costBps) * 1e14;
        uint256 x = cost > poolFee * 1e12 ? cost - poolFee * 1e12 : 0;
        uint256 lim = uint256(ref) * _isqrt((zeroForOne ? 1e18 - x : 1e18 + x) * 1e18) / 1e18;
        if (lim <= TickMath.MIN_SQRT_PRICE) lim = TickMath.MIN_SQRT_PRICE + 1;
        if (lim >= TickMath.MAX_SQRT_PRICE) lim = TickMath.MAX_SQRT_PRICE - 1;
        _inUnlock = true;
        for (uint256 i; i < 3; i++) {
            uint256 gas = gasleft();
            try poolManager.unlock(abi.encode(key, zeroForOne, amountIn, uint160(lim), ref, costBps)) {
                break;
            } catch {
                if (gas < FULL_GAS && gasleft() < gas / 8) revert MoreGas(); // each call inside keeps 1/64 back
                amountIn = (amountIn + 1) / 2;
            }
        }
        _inUnlock = false;
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager) || !_inUnlock) revert BadCallback();
        (PoolKey memory key, bool zeroForOne, uint256 amountIn, uint160 lim, uint160 ref, uint16 costBps) =
            abi.decode(data, (PoolKey, bool, uint256, uint160, uint160, uint16));
        int256 delta = poolManager.swap(key, SwapParams(zeroForOne, -int256(amountIn), lim), "");
        (int128 d0, int128 d1) = (int128(delta >> 128), int128(delta));
        (int128 dIn, int128 dOut) = zeroForOne ? (d0, d1) : (d1, d0);
        uint256 sold = dIn < 0 ? uint256(uint128(-dIn)) : 0;
        uint256 got = dOut > 0 ? uint256(uint128(dOut)) : 0;
        // whatever the pool and the hook did: the sold part brought at least its reference value minus the cost limit
        if (sold == 0 || got == 0 || sold > amountIn || got < _valueUp(sold * (10_000 - costBps), ref, zeroForOne, 10_000)) revert CostTooHigh();
        _settle(key.currency0, d0);
        _settle(key.currency1, d1);
        return "";
    }

    function _settle(address c, int128 amt) internal {
        if (amt < 0) {
            uint256 owe = uint256(uint128(-amt));
            poolManager.sync(c); // also for HYPE: somebody may have left another currency synced in this transaction
            if (c == address(0)) {
                poolManager.settle{value: owe}();
            } else {
                _send(c, address(poolManager), owe);
                poolManager.settle();
            }
        } else if (amt > 0) {
            poolManager.take(c, address(this), uint256(uint128(amt)));
        }
    }

    // ------------------------------------------------------------------ internals
    function _own(uint256 id) internal view returns (Order storage o) {
        o = orders[id];
        if (o.owner != msg.sender) revert NotOwner();
        if (o.shares == 0) revert BadOrder();
    }

    function _onlyKeeper(Order storage o) internal view {
        // a vault whose owner names the confirmer as keeper would leave both roles to one key: no exits there
        if (msg.sender != IPactolusVault(o.vault).keeper() || msg.sender == confirmer) revert NotKeeper();
    }

    /// @dev armed, and not run out yet
    function _live(Order storage o) internal view returns (bool) {
        return o.armedAt != 0 && block.timestamp <= uint256(o.armedAt) + o.delay + FIRE_WINDOW;
    }

    function _disarm(uint256 id) internal {
        Order storage o = orders[id];
        (o.armedAt, o.armedSide, o.confirmedAt) = (0, 0, 0);
        delete confirmedRange[id];
    }

    function _stale(IPactolusVault v) internal view returns (bool) {
        return block.timestamp > uint256(v.refUpdatedAt()) + v.maxRefAge();
    }

    /// @dev Nest factories report a hook that was upgraded to an unapproved implementation; others lack the function
    function _hookChanged(address vault) internal view returns (bool) {
        (bool ok, bytes memory r) = factoryOf(vault).staticcall(abi.encodeCall(IPactolusVaultFactory.hookChanged, (vault)));
        return ok && r.length == 32 && abi.decode(r, (bool));
    }

    /// @dev what a swap in the vault's pool may cost in fees where its hook sets or takes them, in pips; 0 for a pool
    ///      without a hook, all of it (1e6, so no order) where there is one and the vault's factory does not say
    function _hookFee(address vault) internal view returns (uint256) {
        (bool ok, bytes memory r) = factoryOf(vault).staticcall(abi.encodeCall(IPactolusVaultFactory.swapFeeOf, (vault)));
        if (ok && r.length == 32) return abi.decode(r, (uint256));
        return IPactolusVault(vault).hooks() == address(0) ? 0 : 1e6;
    }

    function _follow(IPactolusVault v) internal returns (uint160 p) {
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
    function _check(IPactolusVault v, uint160 lo, uint160 hi, bool toToken1, uint16 costBps, uint32 delay) internal {
        if (!outsidePrice[address(v)]) revert NoOutsidePrice();
        if ((lo == 0 && hi == 0) || (lo != 0 && hi != 0 && lo >= hi) || costBps > MAX_COST_BPS
            || delay < MIN_DELAY || delay > MAX_DELAY) revert BadOrder();
        if (_stale(v)) revert StaleReference();
        uint160 ref = v.refSqrtPriceX96();
        (uint160 pool,, uint24 protocolFee, uint24 lpFee) = stateView.getSlot0(v.poolId());
        if (!_within(ref, pool, v.maxDeviationBps())) revert PriceDeviation();
        uint256 hookFee = _hookFee(address(v));
        if (uint256(costBps) * 100 <= _poolFee(protocolFee, hookFee > lpFee ? hookFee : lpFee, toToken1)) revert CostTooHigh(); // could never sell
        if (_side(ref, lo, hi) != 0 || _side(_follow(v), lo, hi) != 0) revert AlreadyPast();
    }

    /// @dev By the vault's own view of its holdings. On Nest pools its fees not yet collected are an estimate there, 0 before the
    ///      first collection, so an order close to the minimum can fall on either side of it.
    function _checkSize(IPactolusVault v, uint256 shares) internal view {
        (address c0, address c1) = (v.currency0(), v.currency1());
        (uint256 m0, uint256 m1) = (minOrderValue[c0], minOrderValue[c1]);
        if (m0 == 0 && m1 == 0) return;
        // not from inside a payout of the vault, while its holdings and its supply may not fit (older vaults do not say)
        (bool ok, bytes memory r) = address(v).staticcall(abi.encodeWithSignature("locked()"));
        if (ok && r.length == 32 && abi.decode(r, (bool))) revert VaultBusy();
        (uint256 a0, uint256 a1) = v.getTotalAmounts();
        uint256 supply = v.totalSupply();
        (a0, a1) = (FullMath.mulDiv(a0, shares, supply), FullMath.mulDiv(a1, shares, supply));
        uint160 p = v.refSqrtPriceX96();
        if (m0 != 0 && a0 + _value(a1, p, false) >= m0) return;
        if (m1 != 0 && a1 + _value(a0, p, true) >= m1) return;
        revert TooSmall();
    }

    /// @dev swap fee in pips for one direction: LP fee plus v4's protocol fee (12 bits per direction)
    function _poolFee(uint24 protocolFee, uint256 lpFee, bool zeroForOne) internal pure returns (uint256) {
        return lpFee + (zeroForOne ? protocolFee & 0xfff : protocolFee >> 12);
    }

    function _within(uint160 a, uint160 b, uint16 bps) internal pure returns (bool) {
        uint256 r = FullMath.mulDiv(b, Q96, a);
        if (r > 2 * Q96) return false;
        r = FullMath.mulDiv(r, r, Q96);
        uint256 dev = Q96 * bps / 10_000;
        return r <= Q96 + dev && r >= Q96 - dev;
    }

    /// @dev `a` of one currency in the other, at sqrt price `p`: token0 in token1 if `zero`, else token1 in token0
    function _value(uint256 a, uint160 p, bool zero) internal pure returns (uint256) {
        return zero ? FullMath.mulDiv(FullMath.mulDiv(a, p, Q96), p, Q96) : FullMath.mulDiv(FullMath.mulDiv(a, Q96, p), Q96, p);
    }

    /// @dev same, divided by `d` and rounded up: a part of a unit counts as a whole one
    function _valueUp(uint256 a, uint160 p, bool zero, uint256 d) internal pure returns (uint256) {
        return zero ? FullMath.mulDivRoundingUp(FullMath.mulDivRoundingUp(a, p, Q96), p, Q96 * d)
                    : FullMath.mulDivRoundingUp(FullMath.mulDivRoundingUp(a, Q96, p), Q96, uint256(p) * d);
    }

    function _isqrt(uint256 y) internal pure returns (uint256 z) {
        if (y < 4) return y == 0 ? 0 : 1;
        z = y;
        uint256 x = y / 2 + 1;
        while (x < z) { z = x; x = (y / x + x) / 2; }
    }

    function _bal(address c) internal view returns (uint256) {
        return c == address(0) ? address(this).balance : IERC20(c).balanceOf(address(this));
    }

    function _send(address t, address to, uint256 v) internal {
        bool ok;
        bytes memory r;
        if (t == address(0)) (ok,) = to.call{value: v, gas: NATIVE_GAS}("");
        else (ok, r) = t.call(abi.encodeCall(IERC20.transfer, (to, v)));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }
}
