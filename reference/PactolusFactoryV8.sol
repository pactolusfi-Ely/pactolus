// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PactolusVaultV8, PactolusVaultV8Base} from "./PactolusVaultV8.sol";
import {PactolusSplit} from "../src/PactolusSplit.sol";
import {TickMath} from "../src/lib/TickMath.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";

/// @notice V8 = the V7 factory for pools WITH a hook. Anyone can open a Pactolus vault for any initialised Uniswap v4
///         pool that is hookless or uses an allowlisted hook. A hook is allowlisted only through a timelocked
///         propose/apply (or at deploy), only if its permission bits cannot touch withdrawals or take a cut of
///         liquidity (no before/afterRemoveLiquidity, no add/remove return deltas), and only while its code is
///         unchanged since it was allowlisted. Each vault is a cheap EIP-1167 clone of one implementation.
///
///         Community vaults get the same safety settings as official ones: the Pactolus keeper runs them, the
///         factory owner can pause / cap / revoke the keeper, and the performance fee goes to the treasury, with
///         `creatorShareBps` of it to the creator. The creator picks only the pool and the range width; the range
///         starts centred on the current pool price, and the anchor starts at that price.
///         One vault per (pool, width). `official` marks the vaults Pactolus itself vouches for (UI badge only).
contract PactolusFactoryV8 {
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    address public immutable implementation;
    address public immutable pricer;
    uint32 public immutable timelockDelay;

    address public owner;
    address public keeper;
    address public feeRecipient;
    uint16 public performanceFeeBps;
    uint16 public creatorShareBps;
    uint16 public partnerShareBps = 2000;   // share of the creator fees for a launchpad partner (white-label)
    uint256 public defaultCap;

    address[] public vaults;
    mapping(bytes32 => mapping(int24 => address)) public vaultFor; // poolId => width => vault
    mapping(address => bool) public official;
    mapping(address => address) public creatorOf;
    mapping(address => address) public partnerOf;
    mapping(address => bool) public allowedHook;
    mapping(address => bytes32) public hookCodeHash;
    address public pendingHook;
    uint64 public hookReadyAt;

    struct Defaults { address keeper; address feeRecipient; uint16 performanceFeeBps; uint16 creatorShareBps; }
    Defaults public pending;
    uint64 public defaultsReadyAt;
    address public pendingOwner;
    uint64 public ownerReadyAt;

    uint32 public constant GRACE = 3 days;
    uint16 public constant MAX_PERF_FEE = 2000;
    /// @dev hook permission bits (low 14 address bits) that could block or tax withdrawals / liquidity
    uint160 public constant FORBIDDEN_HOOK_FLAGS = (1 << 9) | (1 << 8) | (1 << 1) | (1 << 0);

    event VaultCreated(address indexed vault, bytes32 indexed poolId, address indexed creator, int24 lower, int24 upper);
    event OfficialSet(address indexed vault, bool official);
    event ChangeQueued(bytes32 indexed what, uint64 readyAt);
    event OwnershipTransferred(address indexed from, address indexed to);
    event HookAllowed(address indexed hook, bool allowed);

    error NotOwner();
    error NotReady();
    error PoolNotInitialized();
    error HookNotAllowed();
    error BadConfig();
    error Exists();

    constructor(
        IPoolManager _pm, IStateView _sv, address _impl, address _pricer, address _owner, address _keeper, address _feeRecipient,
        uint16 _perfFeeBps, uint16 _creatorShareBps, uint256 _defaultCap, uint32 _timelockDelay, address[] memory _hooks
    ) {
        for (uint256 i; i < _hooks.length; i++) _allowHook(_hooks[i]);
        if (_pricer.code.length == 0) revert BadConfig();
        pricer = _pricer;
        if (_owner == address(0) || _feeRecipient == address(0) || _impl.code.length == 0 || _perfFeeBps > MAX_PERF_FEE
            || _creatorShareBps > 10_000 || _timelockDelay < 1 hours || _timelockDelay > 30 days) revert BadConfig();
        (poolManager, stateView, implementation, timelockDelay) = (_pm, _sv, _impl, _timelockDelay);
        (owner, keeper, feeRecipient) = (_owner, _keeper, _feeRecipient);
        (performanceFeeBps, creatorShareBps, defaultCap) = (_perfFeeBps, _creatorShareBps, _defaultCap);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @notice Open a vault. `width` = total range width in ticks (a multiple of 2 * tickSpacing, at least 4x).
    function createVault(PoolKey calldata key, int24 width) external returns (address vault) {
        return createVaultFor(key, width, address(0));
    }

    /// @notice White-label: with `partner` set, the creator fees are split between the opener and the partner.
    function createVaultFor(PoolKey calldata key, int24 width, address partner) public returns (address vault) {
        if (key.hooks != address(0) && !hookUsable(key.hooks)) revert HookNotAllowed();
        bytes32 id = keccak256(abi.encode(key));
        (uint160 sqrtP, int24 tick,,) = stateView.getSlot0(id);
        if (sqrtP == 0) revert PoolNotInitialized();
        // one per (pool, width) for everyone else; the owner may add another (so nobody can squat an official slot)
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
                owner: owner,
                keeper: keeper,
                feeRecipient: feeRecipient,
                creator: creatorPayee,
                creatorShareBps: creatorShareBps,
                perfFeeBps: performanceFeeBps,
                cap: defaultCap,
                name: string.concat("Pactolus ", label),
                symbol: string.concat("p", label),
                timelockDelay: timelockDelay,
                seedSqrtPriceX96: sqrtP,
                pricer: pricer
            })
        );
        emit VaultCreated(vault, id, msg.sender, lower, lower + width);
    }

    /// @notice True when vaults may be opened on pools using `hook`: allowlisted, code unchanged since, and no
    ///         permission that could block or tax liquidity going out.
    function hookUsable(address hook) public view returns (bool) {
        return allowedHook[hook] && hook.codehash == hookCodeHash[hook] && hookPermissionsOk(hook);
    }

    /// @notice Uniswap v4 hook permissions are the low 14 bits of the hook's address.
    function hookPermissionsOk(address hook) public pure returns (bool) {
        return uint160(hook) & FORBIDDEN_HOOK_FLAGS == 0;
    }

    function allVaults() external view returns (address[] memory) { return vaults; }
    function vaultCount() external view returns (uint256) { return vaults.length; }

    // ------------------------------------------------------------------ owner
    function setOfficial(address vault, bool on) external onlyOwner {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        official[vault] = on;
        emit OfficialSet(vault, on);
    }

    /// @notice Cap for vaults created from now on (share units); existing vaults keep theirs (their owner can change it).
    function setDefaultCap(uint256 cap) external onlyOwner { defaultCap = cap; }

    /// @notice Removing a hook only stops new vaults on it; existing vaults keep working and stay withdrawable.
    function removeHook(address hook) external onlyOwner {
        allowedHook[hook] = false;
        emit HookAllowed(hook, false);
    }

    function proposeHook(address hook) external onlyOwner {
        if (hook == address(0) || hook.code.length == 0 || !hookPermissionsOk(hook)) revert HookNotAllowed();
        (pendingHook, hookReadyAt) = (hook, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued("hook", hookReadyAt);
    }

    function applyHook() external onlyOwner {
        _ready(hookReadyAt);
        _allowHook(pendingHook);
        (pendingHook, hookReadyAt) = (address(0), 0);
    }

    function _allowHook(address hook) internal {
        if (hook == address(0) || hook.code.length == 0 || !hookPermissionsOk(hook)) revert HookNotAllowed();
        allowedHook[hook] = true;
        hookCodeHash[hook] = hook.codehash;
        emit HookAllowed(hook, true);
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
