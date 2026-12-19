// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PactolusVaultV8, PactolusVaultV8Base, PactolusVaultV8Module} from "./PactolusVaultV8.sol";
import {PactolusSplit} from "./PactolusSplit.sol";
import {TickMath} from "./lib/TickMath.sol";
import {PoolKey, IPoolManager, IStateView} from "./interfaces/IUniswapV4.sol";

/// @dev the parts of a Nest pool hook (an ERC-1967 proxy, one per pool) this factory reads
interface INestHook {
    function poolId() external view returns (bytes32);
    function extsload(bytes32 slot) external view returns (bytes32);
}

/// @notice Pactolus vaults (V8 implementation) on Nest's Uniswap v4 pools on Elysium.
///
///         Every Nest pool has its own hook: an upgradeable ERC-1967 proxy bound to that one pool. Its permission
///         bits include afterRemoveLiquidity and the liquidity return deltas, so the V8 factory refuses it. This
///         factory instead accepts a hook only when all of these hold (checked at creation, and anyone can re-check):
///           - its code is Nest's hook proxy (code hash pinned at deploy),
///           - its permission bits are the Nest ones (pinned at deploy),
///           - it runs the hook implementation Pactolus tested (changeable only through the timelock),
///           - it is bound to exactly the pool the vault is opened on.
///         If Nest upgrades the hook implementation, `pauseIfHookChanged` (callable by anyone) pauses the vault:
///         deposits, compounding and keeper moves stop, withdrawals keep working. Pactolus re-tests the new
///         implementation, approves it through the timelock, then unpauses.
///
///         The factory is the owner of its vaults: the Pactolus owner manages them through `ownerCall` (exactly
///         the powers a V8 vault owner has, no more), and the hook guard can pause them. Everything else is the
///         V8 factory: one vault per (pool, width), range centred on the current price, keeper / fee defaults
///         timelocked, creator share of the performance fee, optional launchpad partner split.
contract PactolusFactoryNest {
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    address public immutable implementation;
    address public immutable pricer;
    uint32 public immutable timelockDelay;
    bytes32 public immutable hookProxyCodeHash;
    uint160 public immutable hookFlags;

    bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    uint160 internal constant FLAG_MASK = (1 << 14) - 1;

    address public owner;
    address public keeper;
    address public feeRecipient;
    uint16 public performanceFeeBps;
    uint16 public creatorShareBps;
    uint16 public partnerShareBps = 2000;
    uint256 public defaultCap;
    address public hookImpl;          // the Nest hook implementation Pactolus tested

    address[] public vaults;
    mapping(bytes32 => mapping(int24 => address)) public vaultFor; // poolId => width => vault
    mapping(address => bool) public official;
    mapping(address => address) public creatorOf;
    mapping(address => address) public partnerOf;

    address public pendingHookImpl;
    uint64 public hookImplReadyAt;
    struct Defaults { address keeper; address feeRecipient; uint16 performanceFeeBps; uint16 creatorShareBps; }
    Defaults public pending;
    uint64 public defaultsReadyAt;
    address public pendingOwner;
    uint64 public ownerReadyAt;

    uint32 public constant GRACE = 3 days;
    uint16 public constant MAX_PERF_FEE = 2000;

    event VaultCreated(address indexed vault, bytes32 indexed poolId, address indexed creator, int24 lower, int24 upper);
    event OfficialSet(address indexed vault, bool official);
    event ChangeQueued(bytes32 indexed what, uint64 readyAt);
    event OwnershipTransferred(address indexed from, address indexed to);
    event HookImplApproved(address indexed impl);
    event PausedForHookChange(address indexed vault, address indexed hookImpl);

    error NotOwner();
    error NotReady();
    error PoolNotInitialized();
    error HookNotAllowed();
    error HookUnchanged();
    error BadConfig();
    error Exists();
    error CallFailed(bytes reason);

    /// @param _refHook any live Nest pool hook: pins the proxy code hash, the permission bits and the implementation
    constructor(
        IPoolManager _pm, IStateView _sv, address _impl, address _pricer, address _owner, address _keeper, address _feeRecipient,
        uint16 _perfFeeBps, uint16 _creatorShareBps, uint256 _defaultCap, uint32 _timelockDelay, address _refHook
    ) {
        if (_owner == address(0) || _feeRecipient == address(0) || _impl.code.length == 0 || _pricer.code.length == 0
            || _refHook.code.length == 0 || _perfFeeBps > MAX_PERF_FEE || _creatorShareBps > 10_000
            || _timelockDelay < 1 hours || _timelockDelay > 30 days) revert BadConfig();
        address hi = hookImplOf(_refHook);
        if (hi.code.length == 0) revert BadConfig();
        (poolManager, stateView, implementation, pricer, timelockDelay) = (_pm, _sv, _impl, _pricer, _timelockDelay);
        (hookProxyCodeHash, hookFlags, hookImpl) = (_refHook.codehash, uint160(_refHook) & FLAG_MASK, hi);
        (owner, keeper, feeRecipient) = (_owner, _keeper, _feeRecipient);
        (performanceFeeBps, creatorShareBps, defaultCap) = (_perfFeeBps, _creatorShareBps, _defaultCap);
        emit HookImplApproved(hi);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ------------------------------------------------------------------ create
    function createVault(PoolKey calldata key, int24 width) external returns (address vault) {
        return createVaultFor(key, width, address(0));
    }

    /// @notice White-label: with `partner` set, the creator fees are split between the opener and the partner.
    function createVaultFor(PoolKey calldata key, int24 width, address partner) public returns (address vault) {
        bytes32 id = keccak256(abi.encode(key));
        if (!hookUsable(key.hooks, id)) revert HookNotAllowed();
        (uint160 sqrtP, int24 tick,,) = stateView.getSlot0(id);
        if (sqrtP == 0) revert PoolNotInitialized();
        if (vaultFor[id][width] != address(0) && msg.sender != owner) revert Exists();
        int24 ts = key.tickSpacing;
        if (ts <= 0 || width < 4 * ts || width > 20_000 || (width / 2) % ts != 0) revert BadConfig();

        int24 c = tick / ts * ts;
        if (tick < 0 && c != tick) c -= ts;
        int24 lower = c - width / 2;
        if (lower < TickMath.MIN_TICK || lower + width > TickMath.MAX_TICK) revert BadConfig();

        vault = _clone(implementation);
        vaultFor[id][width] = vault;
        creatorOf[vault] = msg.sender;
        partnerOf[vault] = partner;
        address creatorPayee = partner == address(0) ? msg.sender : address(new PactolusSplit(msg.sender, partner, partnerShareBps));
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
                creator: creatorPayee,
                creatorShareBps: creatorShareBps,
                perfFeeBps: performanceFeeBps,
                cap: defaultCap,
                name: string.concat("Pactolus Nest ", label),
                symbol: string.concat("pN", label),
                timelockDelay: timelockDelay,
                seedSqrtPriceX96: sqrtP,
                pricer: pricer
            })
        );
        emit VaultCreated(vault, id, msg.sender, lower, lower + width);
    }

    // ------------------------------------------------------------------ hook checks
    /// @notice The implementation behind a Nest hook proxy (read through the hook's own extsload); 0 if unreadable.
    function hookImplOf(address hook) public view returns (address) {
        if (hook.code.length == 0) return address(0);
        (bool ok, bytes memory r) = hook.staticcall{gas: 50_000}(abi.encodeCall(INestHook.extsload, (IMPL_SLOT)));
        if (!ok || r.length != 32) return address(0);
        return address(uint160(uint256(abi.decode(r, (bytes32)))));
    }

    /// @notice True when `hook` is a genuine Nest hook for pool `id`, running the tested implementation.
    function hookUsable(address hook, bytes32 id) public view returns (bool) {
        if (hook == address(0) || hook.codehash != hookProxyCodeHash || uint160(hook) & FLAG_MASK != hookFlags) return false;
        if (hookImplOf(hook) != hookImpl) return false;
        (bool ok, bytes memory r) = hook.staticcall{gas: 50_000}(abi.encodeCall(INestHook.poolId, ()));
        return ok && r.length == 32 && abi.decode(r, (bytes32)) == id;
    }

    /// @notice True when the vault's hook no longer runs the tested implementation (the keeper / anyone should pause).
    function hookChanged(address vault) public view returns (bool) {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        return hookImplOf(PactolusVaultV8(payable(vault)).hooks()) != hookImpl;
    }

    /// @notice Anyone: pause a vault whose Nest hook was upgraded to an untested implementation. Withdrawals stay open.
    function pauseIfHookChanged(address vault) external {
        if (!hookChanged(vault)) revert HookUnchanged();
        if (!PactolusVaultV8(payable(vault)).paused()) PactolusVaultV8Module(payable(vault)).setPaused(true);
        emit PausedForHookChange(vault, hookImplOf(PactolusVaultV8(payable(vault)).hooks()));
    }

    function allVaults() external view returns (address[] memory) { return vaults; }
    function vaultCount() external view returns (uint256) { return vaults.length; }

    // ------------------------------------------------------------------ owner
    /// @notice Manage a vault as its owner (cap, pause, keeper, fee recipient, params, ...). Same powers a V8 vault
    ///         owner has; unpausing a vault whose hook changed is refused until that implementation is approved.
    function ownerCall(address vault, bytes calldata data) external onlyOwner returns (bytes memory) {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        if (bytes4(data) == PactolusVaultV8Module.setPaused.selector && !abi.decode(data[4:], (bool)) && hookChanged(vault)) {
            revert HookNotAllowed();
        }
        (bool ok, bytes memory r) = vault.call(data);
        if (!ok) revert CallFailed(r);
        return r;
    }

    function setOfficial(address vault, bool on) external onlyOwner {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        official[vault] = on;
        emit OfficialSet(vault, on);
    }

    function setDefaultCap(uint256 cap) external onlyOwner { defaultCap = cap; }

    /// @notice After Nest upgrades its hook and Pactolus re-tests it: approve the new implementation (timelocked).
    function proposeHookImpl(address impl) external onlyOwner {
        if (impl.code.length == 0) revert BadConfig();
        (pendingHookImpl, hookImplReadyAt) = (impl, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued("hookImpl", hookImplReadyAt);
    }

    function applyHookImpl() external onlyOwner {
        _ready(hookImplReadyAt);
        hookImpl = pendingHookImpl;
        (pendingHookImpl, hookImplReadyAt) = (address(0), 0);
        emit HookImplApproved(hookImpl);
    }

    function proposeDefaults(Defaults calldata d) external onlyOwner {
        if (d.feeRecipient == address(0) || d.performanceFeeBps > MAX_PERF_FEE || d.creatorShareBps > 10_000) revert BadConfig();
        (pending, defaultsReadyAt) = (d, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued("defaults", defaultsReadyAt);
    }

    function applyDefaults() external onlyOwner {
        _ready(defaultsReadyAt);
        Defaults memory d = pending;
        (keeper, feeRecipient, performanceFeeBps, creatorShareBps) =
            (d.keeper, d.feeRecipient, d.performanceFeeBps, d.creatorShareBps);
        defaultsReadyAt = 0;
    }

    function transferOwnership(address o) external onlyOwner {
        (pendingOwner, ownerReadyAt) = (o, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued("owner", ownerReadyAt);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        _ready(ownerReadyAt);
        emit OwnershipTransferred(owner, pendingOwner);
        (owner, pendingOwner, ownerReadyAt) = (pendingOwner, address(0), 0);
    }

    function _ready(uint64 at) internal view {
        if (at == 0 || block.timestamp < at || block.timestamp > at + GRACE) revert NotReady();
    }

    // ------------------------------------------------------------------ helpers
    /// @dev EIP-1167 minimal proxy
    function _clone(address impl) internal returns (address inst) {
        assembly ("memory-safe") {
            mstore(0x00, or(shr(0xe8, shl(0x60, impl)), 0x3d602d80600a3d3981f3363d3d373d3d3d363d73000000))
            mstore(0x20, or(shl(0x78, impl), 0x5af43d82803e903d91602b57fd5bf3))
            inst := create(0, 0x09, 0x37)
        }
        if (inst == address(0)) revert BadConfig();
    }

    /// @dev token symbol for the share name; never reverts (weird tokens get "?")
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
