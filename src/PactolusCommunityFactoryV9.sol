// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PactolusVaultV9, PactolusVaultV9Base, PactolusVaultV9Module, IPactolusMath, CAP_FROM_OWNER} from "./PactolusVaultV9.sol";
import {TickMath} from "./lib/TickMath.sol";
import {FullMath} from "./lib/FullMath.sol";
import {LiquidityAmounts} from "./lib/LiquidityAmounts.sol";
import {PoolKey, IPoolManager, IStateView} from "./interfaces/IUniswapV4.sol";

/// @dev the one StateView read this factory needs beyond IStateView
interface IStateViewTicks {
    function getTickLiquidity(bytes32 poolId, int24 tick) external view returns (uint128 gross, int128 net);
}

/// @dev PactolusCheckV9: reverts unless the second key's fresh price for the vault agrees with this one
interface ICheckFor { function checkFor(address vault, uint160 sqrtPriceX96) external view returns (uint160); }

/// @dev the parts of a Montra launch token this factory reads
interface IMontraToken {
    function poolId() external view returns (bytes32);      // the pool it was launched in
    function taxRatePips() external view returns (uint256); // what a swap there costs in all, LP fee included
}

/// @notice Permissionless COMMUNITY vaults for Montra launches. Anyone opens a vault on a Uniswap v4 pool that uses
///         the Montra hook and pairs a Montra-launched token (an EIP-1167 copy of an allowlisted Montra token
///         template) with an allowlisted base token. No approval by Pactolus: after the checks below, `open()` (anyone)
///         starts deposits. The vaults are PactolusVaultV9 clones and THIS FACTORY is their owner.
///
///         Checks before opening. `check()` (anyone) counts only when the pool trades at the keeper's fresh reference,
///         the second key's price for the vault agrees with that reference, and the reference is still within
///         START_BAND_BPS of the vault's starting price and inside the vault's range, away from its edges. Reference and
///         second price take time to follow a pool, so moving the pool to them for one transaction is of use only while
///         they are still right: a check says that the price held, not that the pool never moved. CHECKS good ones, at
///         least CHECK_INTERVAL and at most CHECK_GAP apart, open the vault. While the reference is outside the band,
///         anyone may open a new vault in its place, and one call of `check()` then rejects it for good; the same goes
///         for a vault not opened within STALE_AFTER. An exit that nobody recorded before the reference came back does
///         not count.
///
///         Cap. All community vaults of a pool together (at most one per allowed width) share one limit: the lower of
///         `baseCap[base]`, and POOL_SHARE_BPS of the liquidity other people have in the pool. That liquidity is the
///         lowest active liquidity within DEPTH_TICKS of the price, less what Pactolus vaults have at the same place.
///         Against it counts what the pool's community vaults hold, idle tokens too, and the positions of tracked ones.
///         No cap is stored: a vault asks for it at the end of each deposit (`capFor`), when its holdings and those of
///         the others count what was just added. So nobody can leave a wrong one behind, and a lower limit holds at once.
///         It limits deposits, not holdings: tokens that somebody gives to a vault come on top, at the giver's cost.
///
///         Depth. Liquidity can be added or removed for one transaction, so what counts is the lowest of three figures:
///         - what is in the pool at the moment of the deposit;
///         - the keeper's last reading, not older than DEPTH_MAX_AGE;
///         - a slow record of the keeper's readings. It rises to the lowest reading of a DEPTH_HOLD in which all were
///           above it, and falls to the highest of one in which all were below it. A single odd reading does not move
///           it, and it does not matter how small or large it was before. For a pool's first record, or after a
///           DEPTH_HOLD without any liquidity, DEPTH_SETTLE is enough.
///         Only the keeper's own readings, at a settled price, are kept; nobody else can raise or lower them. What the
///         keeper sees is still only what is in the pool at those moments, so `baseCap` stays the hard limit.
///
///         Stop. The admin or the keeper can stop deposits, per vault or everywhere, at once; only the admin resumes.
///         A stop only makes deposit caps 0: rebalancing goes on and withdrawals are never touched.
///         The factory has no other power over a vault than its cap and its keeper.
///
///         These checks cannot tell a good token from a bad one: whoever holds most of a launch token can sell it into
///         the pool, and every liquidity provider in that pool, vault or not, then holds more of it.
contract PactolusCommunityFactoryV9 {
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    address public immutable implementation; // PactolusVaultV9
    address public immutable pricer;         // PactolusMathV9
    address public immutable montraHook;
    bytes32 public immutable montraHookCodeHash;
    address public immutable feeRecipient;   // fee router (PCTLS stakers)
    uint16 public immutable performanceFeeBps;
    uint16 public immutable creatorShareBps;
    uint32 public immutable timelockDelay;
    address public immutable priceCheck;     // the second key's price check, given to every vault (PactolusCheckV9)

    uint32 public constant WARMUP = 2 hours;        // CHECKS * CHECK_INTERVAL
    uint8 public constant CHECKS = 8;
    uint32 public constant CHECK_INTERVAL = 15 minutes;
    uint32 public constant CHECK_GAP = 1 hours;     // a longer silence starts the count again
    uint32 public constant STALE_AFTER = 1 days;
    uint16 public constant START_BAND_BPS = 750;    // reference vs starting price, sqrt (~15% in price)
    uint16 public constant SETTLED_BPS = 50;        // pool vs reference, sqrt (~1% in price)
    uint16 public constant POOL_SHARE_BPS = 2000;
    int24 public constant DEPTH_TICKS = 1000;       // ~10% in price, each way
    uint32 public constant DEPTH_SETTLE = 1 hours;  // liquidity seen for the first time counts only when seen again after this
    uint32 public constant DEPTH_HOLD = 1 days;     // how long readings must stay above (below) the record to raise (lower) it
    uint32 public constant DEPTH_MAX_AGE = 6 hours; // an older reading counts for nothing, and readings further apart are no series
    uint256 public constant MAX_TRACKED = 8;
    uint32 public constant GRACE = 3 days;
    uint256 internal constant MIN_SHARES = 1_000_000; // as in the vault

    address public admin;
    address public keeper;

    address[] public vaults;
    mapping(bytes32 => mapping(int24 => address)) public vaultFor; // poolId => width => vault
    mapping(address => address) public creatorOf;
    mapping(address => uint8) public baseSideOf;   // 0: currency0 is the base token, 1: currency1
    mapping(address => uint64) public createdAt;
    mapping(address => bool) public opened;

    struct Warmup { uint160 startSqrtPriceX96; uint64 lastCheck; uint8 good; bool rejected; }
    mapping(address => Warmup) public warmup;
    struct Depth { uint128 liquidity; uint64 at; uint64 since; }  // the slow record; last reading; start of the series
    mapping(bytes32 => Depth) public depthOf;
    struct Series { uint128 last; uint128 nearest; } // the last reading; the one nearest to the record in the present series
    mapping(bytes32 => Series) public seriesOf;
    mapping(bytes32 => address[]) internal _openVaults;  // community vaults open on a pool
    mapping(bytes32 => address[]) internal _tracked;     // other Pactolus vaults on the pool, counted against the share

    mapping(address => bool) public stopped;
    bool public allStopped;

    mapping(address => uint256) public baseCap;    // base token => cap per vault in its raw units; 0 = not a base
    mapping(address => bool) public montraTemplate;

    struct Pending { address what; uint256 value; uint64 readyAt; }
    Pending public pendingBase;
    Pending public pendingTemplate;
    Pending public pendingAdmin;
    Pending public pendingKeeper;
    Pending public pendingUntrack; // value: the pool id

    event VaultCreated(address indexed vault, bytes32 indexed poolId, address indexed creator, address base, int24 lower, int24 upper);
    event VaultOpened(address indexed vault);
    event Checked(address indexed vault, uint8 good);
    event Rejected(address indexed vault);
    event Stopped(address indexed vault, bool stopped); // address(0): all vaults
    event Tracked(bytes32 indexed poolId, address indexed vault);
    event Untracked(bytes32 indexed poolId, address indexed vault);
    event KeeperRemoved();
    event CapSynced(address indexed vault, uint256 cap);
    event BaseSet(address indexed token, uint256 cap);
    event TemplateAdded(address indexed template);
    event ChangeQueued(bytes32 indexed what, address target, uint256 value, uint64 readyAt);

    error NotAdmin();
    error NotReady();
    error BadConfig();
    error BadPool();
    error NotMontraToken();
    error HookChanged();
    error PoolNotInitialized();
    error Exists();
    error TooEarly();
    error PriceOffAnchor();
    error StaleReference();
    error NotOpen();
    error NotSettled();
    error IsStopped();

    constructor(
        IPoolManager _pm, IStateView _sv, address _impl, address _pricer, address _montraHook, address _admin,
        address _keeper, address _feeRecipient, uint16 _perfFeeBps, uint16 _creatorShareBps, uint32 _timelockDelay,
        address[] memory _bases, uint256[] memory _caps, address[] memory _templates, address _priceCheck
    ) {
        if (_impl.code.length == 0 || _pricer.code.length == 0 || _montraHook.code.length == 0 || _admin == address(0)
            || _feeRecipient == address(0) || _perfFeeBps > 2000 || _creatorShareBps > 10_000
            || _timelockDelay < 1 hours || _timelockDelay > 30 days || _bases.length != _caps.length || _priceCheck.code.length == 0) revert BadConfig();
        (poolManager, stateView, implementation, pricer) = (_pm, _sv, _impl, _pricer);
        (montraHook, montraHookCodeHash) = (_montraHook, _montraHook.codehash);
        (feeRecipient, performanceFeeBps, creatorShareBps, timelockDelay) = (_feeRecipient, _perfFeeBps, _creatorShareBps, _timelockDelay);
        (admin, keeper, priceCheck) = (_admin, _keeper, _priceCheck);
        for (uint256 i; i < _bases.length; i++) _setBase(_bases[i], _caps[i]);
        for (uint256 i; i < _templates.length; i++) _addTemplate(_templates[i]);
    }

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    // ------------------------------------------------------------------ anyone
    /// @notice Open a community vault. `width` = range width in ticks (a multiple of 2 * tickSpacing, at least 4x).
    function createVault(PoolKey calldata key, int24 width) external returns (address vault) {
        if (allStopped) revert IsStopped();
        if (keeper == address(0)) revert BadConfig(); // between removeKeeper and applyKeeper
        if (key.hooks != montraHook) revert BadPool();
        if (montraHook.codehash != montraHookCodeHash) revert HookChanged();
        uint8 side = _baseSide(key.currency0, key.currency1);
        bytes32 id = keccak256(abi.encode(key));
        (uint160 sqrtP, int24 tick,,) = stateView.getSlot0(id);
        if (sqrtP == 0) revert PoolNotInitialized();
        address old = vaultFor[id][width];
        if (old != address(0) && !replaceable(old)) revert Exists();
        int24 ts = key.tickSpacing;
        // a few fixed widths keep the number of vaults per pool small, so their shared cap can be summed on-chain
        if (!allowedWidth(width) || ts < 50 || width < 4 * ts || (width / 2) % ts != 0) revert BadConfig();
        int24 c = tick / ts * ts;
        if (tick < 0 && c != tick) c -= ts;
        int24 lower = c - width / 2;
        if (lower < TickMath.MIN_TICK || lower + width > TickMath.MAX_TICK) revert BadConfig();

        vault = _clone(implementation);
        vaultFor[id][width] = vault;
        creatorOf[vault] = msg.sender;
        baseSideOf[vault] = side;
        createdAt[vault] = uint64(block.timestamp);
        warmup[vault] = Warmup(sqrtP, uint64(block.timestamp), 0, false);
        vaults.push(vault);
        string memory label = string.concat(_sym(key.currency0), "-", _sym(key.currency1));
        PactolusVaultV9(payable(vault)).initialize(
            PactolusVaultV9Base.Init({
                poolManager: poolManager,
                stateView: stateView,
                key: key,
                lower: lower,
                upper: lower + width,
                owner: address(this),
                keeper: keeper,
                feeRecipient: feeRecipient,
                creator: msg.sender,
                creatorShareBps: creatorShareBps,
                perfFeeBps: performanceFeeBps,
                cap: 0,
                name: string.concat("Pactolus Community ", label),
                symbol: string.concat("pc", label),
                timelockDelay: timelockDelay,
                seedSqrtPriceX96: sqrtP,
                pricer: pricer,
                oracle: priceCheck
            })
        );
        emit VaultCreated(vault, id, msg.sender, side == 0 ? key.currency0 : key.currency1, lower, lower + width);
    }

    function allowedWidth(int24 width) public pure returns (bool) {
        return width == 2000 || width == 4000 || width == 8000;
    }

    /// @notice An unopened vault whose price left the band, or that nobody opened in a day, gives its place away.
    function replaceable(address vault) public view returns (bool) {
        if (opened[vault]) return false;
        return warmup[vault].rejected || block.timestamp > createdAt[vault] + STALE_AFTER || !_inStartBand(vault);
    }

    /// @notice Record one price check of an unopened vault, or that its reference has left the band. That needs no settled
    ///         pool: the reference takes at least ten steps to get there, so no short push can fail a vault.
    function check(address vault) external {
        Warmup storage w = _unopened(vault);
        PactolusVaultV9 v = PactolusVaultV9(payable(vault));
        if (!_fresh(v) || v.refUpdatedAt() <= createdAt[vault]) revert StaleReference(); // the first one is not the keeper's
        if (!_inStartBand(vault)) {
            w.rejected = true;
            emit Rejected(vault);
            return;
        }
        _requireSettled(v);
        if (block.timestamp < w.lastCheck + CHECK_INTERVAL) revert TooEarly();
        if (block.timestamp > w.lastCheck + CHECK_GAP) w.good = 1;
        else if (w.good < CHECKS) w.good++;
        w.lastCheck = uint64(block.timestamp);
        _measureDepth(v);
        emit Checked(vault, w.good);
    }

    /// @notice After enough good checks, while the price is still settled and in the band: deposits open.
    function open(address vault) external {
        Warmup storage w = _unopened(vault);
        if (allStopped || stopped[vault]) revert IsStopped();
        if (montraHook.codehash != montraHookCodeHash) revert HookChanged();
        if (w.good < CHECKS || block.timestamp > w.lastCheck + CHECK_GAP) revert TooEarly();
        PactolusVaultV9 v = PactolusVaultV9(payable(vault));
        _requireSettled(v);
        if (!_inStartBand(vault)) revert PriceOffAnchor();
        opened[vault] = true;
        _openVaults[v.poolId()].push(vault);
        PactolusVaultV9Module(payable(vault)).setCap(CAP_FROM_OWNER); // from here on the vault asks capFor
        emit VaultOpened(vault);
    }

    /// @notice The keeper reads the pool's liquidity, also while deposits are stopped. From anybody else it changes nothing:
    ///         the cap is always the present one.
    function syncCap(address vault) external {
        if (!opened[vault]) revert NotOpen();
        PactolusVaultV9 v = PactolusVaultV9(payable(vault));
        if (!_fresh(v)) revert StaleReference();
        (uint160 pool,) = v.sqrtPrice();
        if (!IPactolusMath(pricer).within(v.refSqrtPriceX96(), pool, v.maxDeviationBps())) revert NotSettled();
        _measureDepth(v);
        emit CapSynced(vault, capFor(vault));
    }

    /// @notice The liquidity of others that counts for a pool's vaults now (see the top): the lowest of record, last reading
    ///         and present state.
    function countedDepth(bytes32 id, int24 ts) public view returns (uint256 d) {
        d = depthOf[id].liquidity;
        if (d == 0 || block.timestamp > uint256(depthOf[id].at) + DEPTH_MAX_AGE) return 0;
        uint256 x = seriesOf[id].last;
        if (x < d) d = x;
        x = outsideLiquidity(id, ts);
        if (x < d) d = x;
    }

    /// @notice The share cap of a vault at this moment. 0: not open, stopped, stale reference, or no recent reading.
    function capFor(address vault) public view returns (uint256) {
        if (!opened[vault] || stopped[vault] || allStopped) return 0;
        PactolusVaultV9 v = PactolusVaultV9(payable(vault));
        if (!_fresh(v)) return 0;
        uint160 p = v.refSqrtPriceX96();
        uint8 side = baseSideOf[vault];
        uint256 limit = baseCap[side == 0 ? v.currency0() : v.currency1()];
        uint256 room; // liquidity units left for this vault
        {
            bytes32 id = v.poolId();
            room = countedDepth(id, v.tickSpacing()) * POOL_SHARE_BPS / 10_000;
            address[] storage o = _openVaults[id];
            for (uint256 i; i < o.length; i++) {
                PactolusVaultV9 x = PactolusVaultV9(payable(o[i]));
                // one without holders does not count: nobody could take out again what somebody gave to it
                if (o[i] == vault || x.totalSupply() <= MIN_SHARES) continue;
                uint256 worth = _worth(x, p, side);
                limit = _sub(limit, worth);
                // in liquidity: what all of it would be in its range, idle tokens too, since those go in with its next move
                (uint256 unit,,) = _unit(x, p, side);
                uint256 all = FullMath.mulDiv(worth, 1e24, unit + 1);
                uint256 placed = _liquidityOf(x);
                room = _sub(room, all > placed ? all : placed);
            }
            o = _tracked[id];
            for (uint256 i; i < o.length; i++) room = _sub(room, _liquidityOf(PactolusVaultV9(payable(o[i]))));
        }
        (uint256 val, uint256 x0, uint256 x1) = _unit(v, p, side);
        if (val == 0) return 0;
        uint256 byDepth = FullMath.mulDiv(room, val, 1e24);
        if (byDepth < limit) limit = byDepth;

        uint256 supply = v.totalSupply();
        uint256 value = _worth(v, p, side);
        // empty: a first deposit mints max(amount0, amount1) shares, size the cap for one worth `limit`
        if (supply <= MIN_SHARES || value == 0) return FullMath.mulDiv(x0 > x1 ? x0 : x1, limit, val);
        return FullMath.mulDiv(supply, limit, value);
    }

    /// @notice Lowest liquidity others have active within DEPTH_TICKS of the pool price. What Pactolus vaults have is taken
    ///         off where it is active, between each two ticks, before the lowest is picked.
    function outsideLiquidity(bytes32 id, int24 ts) public view returns (uint128) {
        (, int24 tick,,) = stateView.getSlot0(id);
        Held[] memory held = _held(id);
        int256 here = int256(uint256(stateView.getLiquidity(id)));
        int24 c = tick / ts * ts;
        if (tick < 0 && c != tick) c -= ts;
        int256 l = here;
        int256 low = l - _heldAt(held, c);
        for (int24 t = c; t > tick - DEPTH_TICKS; t -= ts) {      // going down: leaving a tick subtracts its net
            (, int128 net) = IStateViewTicks(address(stateView)).getTickLiquidity(id, t);
            l -= net;
            int256 x = l - _heldAt(held, t - ts);
            if (x < low) low = x;
        }
        l = here;
        for (int24 t = c + ts; t <= tick + DEPTH_TICKS; t += ts) { // going up: crossing a tick adds its net
            (, int128 net) = IStateViewTicks(address(stateView)).getTickLiquidity(id, t);
            l += net;
            int256 x = l - _heldAt(held, t);
            if (x < low) low = x;
        }
        return low <= 0 ? 0 : uint128(uint256(low));
    }

    /// @notice The total fee of a swap in the vault's pool, in pips, from the token launched in that pool; 1e6 when it cannot
    ///         be read. PactolusExitsV9 asks this before it accepts an order.
    function swapFeeOf(address vault) external view returns (uint256) {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        PactolusVaultV9 v = PactolusVaultV9(payable(vault));
        address[2] memory c = [v.currency0(), v.currency1()];
        for (uint256 i; i < 2; i++) {
            if (!isMontraToken(c[i])) continue;
            try IMontraToken(c[i]).poolId() returns (bytes32 id) { if (id != v.poolId()) continue; } catch { continue; }
            try IMontraToken(c[i]).taxRatePips() returns (uint256 pips) { return pips; } catch {}
        }
        return 1e6;
    }

    function openVaults(bytes32 id) external view returns (address[] memory) { return _openVaults[id]; }
    function trackedVaults(bytes32 id) external view returns (address[] memory) { return _tracked[id]; }
    function allVaults() external view returns (address[] memory) { return vaults; }
    function vaultCount() external view returns (uint256) { return vaults.length; }

    /// @notice True for an EIP-1167 copy of an allowlisted Montra token template.
    function isMontraToken(address t) public view returns (bool) {
        if (t.code.length != 45) return false;
        bytes memory c = t.code;
        bytes32 head;
        bytes32 tail;
        address impl;
        assembly ("memory-safe") {
            head := mload(add(c, 0x20))            // bytes 0..31
            tail := mload(add(c, 0x2d))            // bytes 13..44
            impl := shr(96, mload(add(c, 0x2a)))   // bytes 10..29
        }
        // 363d3d373d3d3d363d73 <impl> 5af43d82803e903d91602b57fd5bf3
        if (bytes10(head) != bytes10(0x363d3d373d3d3d363d73)) return false;
        if (bytes15(tail << 136) != bytes15(0x5af43d82803e903d91602b57fd5bf3)) return false;
        return montraTemplate[impl];
    }

    // ------------------------------------------------------------------ stop (deposits only)
    /// @notice Stop (admin or keeper) or resume (admin) deposits into some vaults, at once.
    function stop(address[] calldata list, bool on) external {
        if (msg.sender != admin && (!on || msg.sender != keeper)) revert NotAdmin();
        for (uint256 i; i < list.length; i++) {
            if (creatorOf[list[i]] == address(0)) revert BadConfig();
            stopped[list[i]] = on;
            emit Stopped(list[i], on);
        }
    }

    /// @notice Stop (admin or keeper) or resume (admin) the whole factory: no new vaults, no openings, every cap is 0.
    function stopAll(bool on) external {
        if (msg.sender != admin && (!on || msg.sender != keeper)) revert NotAdmin();
        allStopped = on;
        emit Stopped(address(0), on);
    }

    // ------------------------------------------------------------------ admin (adds only, timelocked)
    /// @notice Count another Pactolus vault (official, or an older version) against its pool's share. It can only
    ///         lower community caps, so it needs no timelock. Its answers are asked for at each deposit: never add a
    ///         contract that is not one of ours, it could close the pool's community vaults until it is taken off.
    function track(address vault) external onlyAdmin {
        PactolusVaultV9 v = PactolusVaultV9(payable(vault));
        bytes32 id = v.poolId();
        _push(new Held[](2), 0, v); // must answer
        address[] storage o = _tracked[id];
        if (creatorOf[vault] != address(0) || o.length >= MAX_TRACKED) revert BadConfig();
        for (uint256 i; i < o.length; i++) if (o[i] == vault) revert Exists();
        o.push(vault);
        emit Tracked(id, vault);
    }

    /// @notice Stop counting a tracked vault (timelocked: it can raise caps).
    function proposeUntrack(bytes32 id, address vault) external onlyAdmin {
        _queue(pendingUntrack, "untrack", vault, uint256(id));
    }

    function applyUntrack() external onlyAdmin {
        Pending memory p = pendingUntrack;
        _ready(p.readyAt);
        delete pendingUntrack;
        address[] storage o = _tracked[bytes32(p.value)];
        uint256 n = o.length;
        for (uint256 i; i < n; i++) {
            if (o[i] != p.what) continue;
            o[i] = o[n - 1];
            o.pop();
            emit Untracked(bytes32(p.value), p.what);
            return;
        }
        revert BadConfig();
    }

    /// @notice Add a base token, or change the cap of one. Never a launch token: a vault keeps the base it was created with,
    ///         and vaults of one pool with different bases would not share one limit.
    function proposeBase(address token, uint256 cap) external onlyAdmin {
        if (cap == 0 || (token != address(0) && token.code.length == 0)) revert BadConfig();
        _queue(pendingBase, "base", token, cap);
    }

    function applyBase() external onlyAdmin {
        Pending memory p = pendingBase;
        _ready(p.readyAt);
        delete pendingBase;
        _setBase(p.what, p.value);
    }

    function proposeTemplate(address template) external onlyAdmin {
        if (template.code.length == 0) revert BadConfig();
        _queue(pendingTemplate, "template", template, 0);
    }

    function applyTemplate() external onlyAdmin {
        Pending memory p = pendingTemplate;
        _ready(p.readyAt);
        delete pendingTemplate;
        _addTemplate(p.what);
    }

    /// @notice Safety: take the keeper away from one vault at once (withdrawals keep working without a keeper).
    function revokeKeeper(address vault) external onlyAdmin {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        PactolusVaultV9Module(payable(vault)).revokeKeeper();
    }

    /// @notice Safety: take the keeper's role in this factory away at once (stops, readings, the keeper of new vaults).
    ///         Until a new one applies no vault can be created. The vaults keep theirs: see revokeKeeper.
    function removeKeeper() external onlyAdmin {
        keeper = address(0);
        emit KeeperRemoved();
    }

    /// @notice New keeper for vaults created from now on (timelocked). To replace a key: apply it here first, and only
    ///         then call proposeVaultKeeper for each vault.
    function proposeKeeper(address k) external onlyAdmin {
        _queue(pendingKeeper, "keeper", k, 0);
    }

    function applyKeeper() external onlyAdmin {
        _ready(pendingKeeper.readyAt);
        keeper = pendingKeeper.what;
        delete pendingKeeper;
    }

    /// @notice Hand an existing vault the factory's current keeper (the vault's own timelock applies).
    function proposeVaultKeeper(address vault) external onlyAdmin {
        if (creatorOf[vault] == address(0) || keeper == address(0)) revert BadConfig();
        PactolusVaultV9Module(payable(vault)).proposeKeeper(keeper);
    }

    /// @notice Refused when the factory has another keeper by now than the one proposed for the vault.
    function applyVaultKeeper(address vault) external onlyAdmin {
        if (creatorOf[vault] == address(0) || PactolusVaultV9Module(payable(vault)).pendingKeeper() != keeper) revert BadConfig();
        PactolusVaultV9Module(payable(vault)).applyKeeper();
    }

    function transferAdmin(address a) external onlyAdmin {
        if (a == address(0)) revert BadConfig();
        _queue(pendingAdmin, "admin", a, 0);
    }

    function acceptAdmin() external {
        Pending memory p = pendingAdmin;
        if (msg.sender != p.what) revert NotAdmin();
        _ready(p.readyAt);
        delete pendingAdmin;
        admin = p.what;
    }

    // ------------------------------------------------------------------ internals
    function _queue(Pending storage p, bytes32 change, address what, uint256 value) internal {
        (p.what, p.value, p.readyAt) = (what, value, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued(change, what, value, p.readyAt);
    }

    function _baseSide(address c0, address c1) internal view returns (uint8) {
        // the base is the allowlisted side; the other side must be a Montra launch (or a base itself)
        if (baseCap[c1] != 0 && (isMontraToken(c0) || baseCap[c0] != 0)) return 1;
        if (baseCap[c0] != 0 && isMontraToken(c1)) return 0;
        revert NotMontraToken();
    }

    /// @dev Keep a reading: only the keeper's, at a settled price. The record moves as described at the top.
    function _measureDepth(PactolusVaultV9 v) internal {
        (uint160 pool,) = v.sqrtPrice();
        if (msg.sender != keeper || !_near(pool, v.refSqrtPriceX96(), SETTLED_BPS)) return;
        bytes32 id = v.poolId();
        (Depth storage d, Series storage s) = (depthOf[id], seriesOf[id]);
        uint128 seen = outsideLiquidity(id, v.tickSpacing());
        (uint128 was, uint128 near) = (d.liquidity, s.nearest);
        bool goesOn = block.timestamp <= uint256(d.at) + DEPTH_MAX_AGE
            && (seen > was ? near > was : seen < was && near < was); // on the same side of the record as the ones before
        if (!goesOn) {
            (s.nearest, d.since) = (seen, uint64(block.timestamp));
        } else {
            if (seen > was ? seen < near : seen > near) s.nearest = near = seen;
            if (block.timestamp >= uint256(d.since) + (was == 0 ? DEPTH_SETTLE : DEPTH_HOLD)) {
                (d.liquidity, s.nearest, d.since) = (near, seen, uint64(block.timestamp));
            }
        }
        (s.last, d.at) = (seen, uint64(block.timestamp));
    }

    /// @dev a vault this factory made, still holding its (pool, width) place, not opened and not rejected
    function _unopened(address vault) internal view returns (Warmup storage w) {
        w = warmup[vault];
        if (creatorOf[vault] == address(0) || opened[vault] || w.rejected) revert BadConfig();
        PactolusVaultV9 v = PactolusVaultV9(payable(vault));
        if (vaultFor[v.poolId()][v.rangeWidth()] != vault) revert BadConfig();
    }

    function _fresh(PactolusVaultV9 v) internal view returns (bool) {
        return block.timestamp <= v.refUpdatedAt() + v.maxRefAge();
    }

    /// @dev a keeper reference posted recently, the second key's price at it, and the pool trading at it
    function _requireSettled(PactolusVaultV9 v) internal view {
        if (!_fresh(v)) revert StaleReference();
        (uint160 pool,) = v.sqrtPrice();
        uint160 ref = v.refSqrtPriceX96();
        if (!_near(pool, ref, SETTLED_BPS)) revert NotSettled();
        ICheckFor(priceCheck).checkFor(address(v), ref);
    }

    /// @dev the reference is near the starting price, and where the vault can work: inside its range, not in the edges
    function _inStartBand(address vault) internal view returns (bool) {
        PactolusVaultV9 v = PactolusVaultV9(payable(vault));
        uint160 ref = v.refSqrtPriceX96();
        int24 edge = v.edgeTicks();
        return _near(ref, warmup[vault].startSqrtPriceX96, START_BAND_BPS)
            && ref >= TickMath.getSqrtPriceAtTick(v.lower() + edge) && ref < TickMath.getSqrtPriceAtTick(v.upper() - edge);
    }

    /// @dev all a vault holds, in base tokens
    function _worth(PactolusVaultV9 v, uint160 p, uint8 side) internal view returns (uint256) {
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        return _inBase(t0, t1, p, side);
    }

    /// @dev 1e24 units of liquidity in a vault's range: their worth in base tokens, and the two amounts
    function _unit(PactolusVaultV9 v, uint160 p, uint8 side) internal view returns (uint256 val, uint256 x0, uint256 x1) {
        (x0, x1) = LiquidityAmounts.getAmountsForLiquidity(
            p, TickMath.getSqrtPriceAtTick(v.lower()), TickMath.getSqrtPriceAtTick(v.upper()), 1e24
        );
        val = _inBase(x0, x1, p, side);
    }

    function _liquidityOf(PactolusVaultV9 v) internal view returns (uint256) {
        return uint256(v.positionLiquidity()) + v.limitLiquidity();
    }

    /// @dev one position of a Pactolus vault: liquidity from tick `lower` up to `upper`
    struct Held { int24 lower; int24 upper; uint128 liquidity; }

    function _held(bytes32 id) internal view returns (Held[] memory h) {
        address[] storage o = _openVaults[id];
        address[] storage t = _tracked[id];
        h = new Held[](2 * (o.length + t.length));
        for (uint256 i; i < o.length; i++) _push(h, 2 * i, PactolusVaultV9(payable(o[i])));
        for (uint256 i; i < t.length; i++) _push(h, 2 * (o.length + i), PactolusVaultV9(payable(t[i])));
    }

    function _push(Held[] memory h, uint256 i, PactolusVaultV9 v) internal view {
        h[i] = Held(v.lower(), v.upper(), v.positionLiquidity());
        h[i + 1] = Held(v.limitLower(), v.limitUpper(), v.limitLiquidity());
    }

    /// @dev how much of it is active just above `tick`
    function _heldAt(Held[] memory h, int24 tick) internal pure returns (int256 sum) {
        for (uint256 i; i < h.length; i++) if (h[i].lower <= tick && tick < h[i].upper) sum += int256(uint256(h[i].liquidity));
    }

    function _sub(uint256 a, uint256 b) internal pure returns (uint256) { return a > b ? a - b : 0; }

    /// @dev value of (a0, a1) in base-token units at sqrt price p (token1 per token0)
    function _inBase(uint256 a0, uint256 a1, uint160 p, uint8 side) internal pure returns (uint256) {
        if (side == 0) return a0 + FullMath.mulDiv(FullMath.mulDiv(a1, 1 << 96, p), 1 << 96, p);
        return a1 + FullMath.mulDiv(FullMath.mulDiv(a0, p, 1 << 96), p, 1 << 96);
    }

    function _near(uint160 a, uint160 b, uint16 bps) internal pure returns (bool) {
        uint256 d = a > b ? a - b : b - a;
        return d * 10_000 <= uint256(b) * bps;
    }

    function _setBase(address token, uint256 cap) internal {
        if (cap == 0) revert BadConfig();
        baseCap[token] = cap;
        emit BaseSet(token, cap);
    }

    function _addTemplate(address t) internal {
        if (t.code.length == 0) revert BadConfig();
        montraTemplate[t] = true;
        emit TemplateAdded(t);
    }

    function _ready(uint64 at) internal view {
        if (at == 0 || block.timestamp < at || block.timestamp > at + GRACE) revert NotReady();
    }

    /// @dev EIP-1167 minimal proxy
    function _clone(address impl) internal returns (address inst) {
        assembly ("memory-safe") {
            mstore(0x00, or(shr(0xe8, shl(0x60, impl)), 0x3d602d80600a3d3981f3363d3d373d3d3d363d73000000))
            mstore(0x20, or(shl(0x78, impl), 0x5af43d82803e903d91602b57fd5bf3))
            inst := create(0, 0x09, 0x37)
        }
        if (inst == address(0)) revert BadConfig();
    }

    /// @dev token symbol for the share name; never reverts (weird tokens get "?", native is HYPE)
    function _sym(address t) internal view returns (string memory) {
        if (t == address(0)) return "HYPE";
        (bool ok, bytes memory r) = t.staticcall{gas: 50_000}(abi.encodeWithSignature("symbol()"));
        if (!ok || r.length < 64) return "?";
        (uint256 at, uint256 len) = abi.decode(r, (uint256, uint256));
        if (at != 32 || len > r.length - 64) return "?"; // no string: the decoder would revert
        string memory s = abi.decode(r, (string));
        bytes memory b = bytes(s);
        if (b.length == 0 || b.length > 12) return "?";
        for (uint256 i; i < b.length; i++) {
            bytes1 ch = b[i];
            if (!((ch >= "0" && ch <= "9") || (ch >= "A" && ch <= "Z") || (ch >= "a" && ch <= "z"))) return "?";
        }
        return s;
    }
}
