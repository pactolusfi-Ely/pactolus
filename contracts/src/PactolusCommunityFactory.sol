// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PactolusVaultV8, PactolusVaultV8Base, PactolusVaultV8Module} from "./PactolusVaultV8.sol";
import {TickMath} from "./lib/TickMath.sol";
import {FullMath} from "./lib/FullMath.sol";
import {LiquidityAmounts} from "./lib/LiquidityAmounts.sol";
import {PoolKey, IPoolManager, IStateView} from "./interfaces/IUniswapV4.sol";

/// @notice Permissionless COMMUNITY vaults for Montra launches. Anyone opens a vault on a Uniswap v4 pool that uses
///         the Montra hook and pairs a Montra-launched token (an EIP-1167 copy of an allowlisted Montra token
///         template) with an allowlisted base token (HYPE, KNTQ, MONTRA, USDC, ... added later behind a timelock).
///         No approval by Pactolus: after a short warm-up anyone calls `open()` and deposits start.
///
///         The vaults are PactolusVaultV8 clones (same engine: keeper-run range, fee compounding, any-mix deposits,
///         withdrawals never blocked). THIS FACTORY is their owner, and it can only do what is written here:
///         - keep each vault's deposit cap at `baseCap[base]` worth of the base token, recomputed by anyone with
///           `syncCap()` from the vault's holdings at the keeper's reference price (not the spot price);
///         - the admin may revoke a vault's keeper at once (safety) and set a new keeper behind the vault's timelock.
///         It never pauses vaults, never changes fees, pools or ranges, and has no way to touch deposits.
///
///         Warm-up: a vault takes no deposits until WARMUP has passed AND the pool trades within OPEN_BAND_BPS of the
///         vault's anchor (its starting price, which the keeper's references pull at most 5%/day toward the market).
///         A price pushed just to open a vault at a fake price has to be held for hours against arbitrage.
///
///         The admin can only ADD options (base tokens with their cap, Montra templates), each behind the timelock.
contract PactolusCommunityFactory {
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    address public immutable implementation; // PactolusVaultV8
    address public immutable pricer;         // PactolusMathV7
    address public immutable montraHook;
    bytes32 public immutable montraHookCodeHash;
    address public immutable feeRecipient;   // fee router (PCTLS stakers)
    uint16 public immutable performanceFeeBps;
    uint16 public immutable creatorShareBps;
    uint32 public immutable timelockDelay;

    uint32 public constant WARMUP = 2 hours;
    uint16 public constant OPEN_BAND_BPS = 300;   // pool sqrt price within 3% of the anchor (~6% in price)
    uint32 public constant GRACE = 3 days;
    uint256 internal constant MIN_SHARES = 1000;

    address public admin;
    address public keeper;

    address[] public vaults;
    mapping(bytes32 => mapping(int24 => address)) public vaultFor; // poolId => width => vault
    mapping(address => address) public creatorOf;
    mapping(address => uint8) public baseSideOf;   // 0: currency0 is the base token, 1: currency1
    mapping(address => uint64) public createdAt;
    mapping(address => bool) public opened;

    mapping(address => uint256) public baseCap;    // base token => cap per vault in its raw units; 0 = not a base
    mapping(address => bool) public montraTemplate;

    struct Pending { address what; uint256 value; uint64 readyAt; }
    Pending public pendingBase;
    Pending public pendingTemplate;
    Pending public pendingAdmin;
    Pending public pendingKeeper;

    event VaultCreated(address indexed vault, bytes32 indexed poolId, address indexed creator, address base, int24 lower, int24 upper);
    event VaultOpened(address indexed vault);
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

    constructor(
        IPoolManager _pm, IStateView _sv, address _impl, address _pricer, address _montraHook, address _admin,
        address _keeper, address _feeRecipient, uint16 _perfFeeBps, uint16 _creatorShareBps, uint32 _timelockDelay,
        address[] memory _bases, uint256[] memory _caps, address[] memory _templates
    ) {
        if (_impl.code.length == 0 || _pricer.code.length == 0 || _montraHook.code.length == 0 || _admin == address(0)
            || _feeRecipient == address(0) || _perfFeeBps > 2000 || _creatorShareBps > 10_000
            || _timelockDelay < 1 hours || _timelockDelay > 30 days || _bases.length != _caps.length) revert BadConfig();
        (poolManager, stateView, implementation, pricer) = (_pm, _sv, _impl, _pricer);
        (montraHook, montraHookCodeHash) = (_montraHook, _montraHook.codehash);
        (feeRecipient, performanceFeeBps, creatorShareBps, timelockDelay) = (_feeRecipient, _perfFeeBps, _creatorShareBps, _timelockDelay);
        (admin, keeper) = (_admin, _keeper);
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
        if (key.hooks != montraHook) revert BadPool();
        if (montraHook.codehash != montraHookCodeHash) revert HookChanged();
        uint8 side = _baseSide(key.currency0, key.currency1);
        bytes32 id = keccak256(abi.encode(key));
        (uint160 sqrtP, int24 tick,,) = stateView.getSlot0(id);
        if (sqrtP == 0) revert PoolNotInitialized();
        if (vaultFor[id][width] != address(0)) revert Exists();
        int24 ts = key.tickSpacing;
        if (ts <= 0 || width < 4 * ts || width > 20_000 || (width / 2) % ts != 0) revert BadConfig();
        int24 c = tick / ts * ts;
        if (tick < 0 && c != tick) c -= ts;
        int24 lower = c - width / 2;
        if (lower < TickMath.MIN_TICK || lower + width > TickMath.MAX_TICK) revert BadConfig();

        vault = _clone(implementation);
        vaultFor[id][width] = vault;
        creatorOf[vault] = msg.sender;
        baseSideOf[vault] = side;
        createdAt[vault] = uint64(block.timestamp);
        vaults.push(vault);
        string memory label = string.concat(_sym(key.currency0), "-", _sym(key.currency1));
        PactolusVaultV8(payable(vault)).initialize(
            PactolusVaultV8Base.Init({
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
                pricer: pricer
            })
        );
        emit VaultCreated(vault, id, msg.sender, side == 0 ? key.currency0 : key.currency1, lower, lower + width);
    }

    /// @notice After the warm-up, while the pool trades near the vault's anchor: deposits open (cap set).
    function open(address vault) external {
        if (creatorOf[vault] == address(0) || opened[vault]) revert BadConfig();
        if (block.timestamp < createdAt[vault] + WARMUP) revert TooEarly();
        PactolusVaultV8 v = PactolusVaultV8(payable(vault));
        (uint160 pool,) = v.sqrtPrice();
        if (!_near(pool, v.anchorSqrtPriceX96(), OPEN_BAND_BPS)) revert PriceOffAnchor();
        opened[vault] = true;
        emit VaultOpened(vault);
        _syncCap(v);
    }

    /// @notice Re-set an open vault's share cap to `baseCap` worth of its base token (at the keeper reference).
    function syncCap(address vault) external {
        if (!opened[vault]) revert NotOpen();
        _syncCap(PactolusVaultV8(payable(vault)));
    }

    /// @notice The share cap that `syncCap` would set now (0 if the reference is stale or the vault is not open).
    function capFor(address vault) public view returns (uint256) {
        if (!opened[vault]) return 0;
        PactolusVaultV8 v = PactolusVaultV8(payable(vault));
        uint160 p = v.refSqrtPriceX96();
        if (p == 0 || block.timestamp > v.refUpdatedAt() + v.maxRefAge()) return 0;
        uint8 side = baseSideOf[vault];
        uint256 limit = baseCap[side == 0 ? v.currency0() : v.currency1()];
        uint256 supply = v.totalSupply();
        if (supply == 0) {
            // first deposit mints max(amount0, amount1) shares: size that for a deposit worth `limit`
            uint160 sa = TickMath.getSqrtPriceAtTick(v.lower());
            uint160 sb = TickMath.getSqrtPriceAtTick(v.upper());
            (uint256 x0, uint256 x1) = LiquidityAmounts.getAmountsForLiquidity(p, sa, sb, 1e18);
            uint256 val = _inBase(x0, x1, p, side);
            if (val == 0) return 0;
            return FullMath.mulDiv(x0 > x1 ? x0 : x1, limit, val);
        }
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        uint256 value = _inBase(t0, t1, p, side);
        if (value == 0) return supply;
        return FullMath.mulDiv(supply, limit, value);
    }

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

    // ------------------------------------------------------------------ admin (adds only, timelocked)
    function proposeBase(address token, uint256 cap) external onlyAdmin {
        if (cap == 0 || (token != address(0) && token.code.length == 0)) revert BadConfig();
        pendingBase = Pending(token, cap, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued("base", token, cap, pendingBase.readyAt);
    }

    function applyBase() external onlyAdmin {
        Pending memory p = pendingBase;
        _ready(p.readyAt);
        delete pendingBase;
        _setBase(p.what, p.value);
    }

    function proposeTemplate(address template) external onlyAdmin {
        if (template.code.length == 0) revert BadConfig();
        pendingTemplate = Pending(template, 0, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued("template", template, 0, pendingTemplate.readyAt);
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
        PactolusVaultV8Module(payable(vault)).revokeKeeper();
    }

    /// @notice New keeper for vaults created from now on (timelocked).
    function proposeKeeper(address k) external onlyAdmin {
        pendingKeeper = Pending(k, 0, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued("keeper", k, 0, pendingKeeper.readyAt);
    }

    function applyKeeper() external onlyAdmin {
        _ready(pendingKeeper.readyAt);
        keeper = pendingKeeper.what;
        delete pendingKeeper;
    }

    /// @notice Hand an existing vault the factory's current keeper (the vault's own timelock applies).
    function proposeVaultKeeper(address vault) external onlyAdmin {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        PactolusVaultV8Module(payable(vault)).proposeKeeper(keeper);
    }

    function applyVaultKeeper(address vault) external onlyAdmin {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        PactolusVaultV8Module(payable(vault)).applyKeeper();
    }

    function transferAdmin(address a) external onlyAdmin {
        if (a == address(0)) revert BadConfig();
        pendingAdmin = Pending(a, 0, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued("admin", a, 0, pendingAdmin.readyAt);
    }

    function acceptAdmin() external {
        Pending memory p = pendingAdmin;
        if (msg.sender != p.what) revert NotAdmin();
        _ready(p.readyAt);
        delete pendingAdmin;
        admin = p.what;
    }

    // ------------------------------------------------------------------ internals
    function _baseSide(address c0, address c1) internal view returns (uint8) {
        // the base is the allowlisted side; the other side must be a Montra launch (or a base itself)
        if (baseCap[c1] != 0 && (isMontraToken(c0) || baseCap[c0] != 0)) return 1;
        if (baseCap[c0] != 0 && isMontraToken(c1)) return 0;
        revert NotMontraToken();
    }

    function _syncCap(PactolusVaultV8 v) internal {
        uint256 cap = capFor(address(v));
        if (cap == 0) revert StaleReference();
        PactolusVaultV8Module(payable(address(v))).setCap(cap);
        emit CapSynced(address(v), cap);
    }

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
