// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PactolusLaunchVaultV52} from "./PactolusLaunchVaultV52.sol";
import {PactolusSplit} from "./PactolusSplit.sol";
import {TickMath} from "./lib/TickMath.sol";
import {PoolKey, IPoolManager, IStateView} from "./interfaces/IUniswapV4.sol";

/// @title PactolusFactoryV52
/// @notice Anyone can open a single-sided launch vault (sell wall or buy wall) on a Uniswap v4 pool that is hookless
///         or uses an allowlisted hook. Vaults are EIP-1167 clones of a timelocked implementation.
///
///         Hooks: the owner allowlists a hook behind the timelock. A hook is refused, at allowlisting and at every
///         vault creation, if its address grants any permission that could block or tax a withdrawal or a deposit's
///         liquidity (beforeRemoveLiquidity, afterRemoveLiquidity, afterRemoveLiquidityReturnsDelta,
///         afterAddLiquidityReturnsDelta). Its code hash is pinned when it is allowlisted.
///
///         Partners: a vault created with `partner` set gets a PactolusSplit as its creator, so the creator fees are
///         shared between the project (msg.sender) and the partner (partnerShareBps).
contract PactolusFactoryV52 {
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    uint32 public immutable timelockDelay;

    address public owner;
    address public launchImplementation;
    address public feeRecipient;
    uint16 public performanceFeeBps;
    uint16 public creatorShareBps;
    uint16 public partnerShareBps;   // share of the creator fees that goes to a partner, when there is one
    uint256 public defaultCap;

    address[] public vaults;
    mapping(address => address) public creatorOf;   // the project that opened the vault
    mapping(address => address) public partnerOf;
    mapping(address => bool) public official;
    mapping(address => bool) public allowedHook;
    mapping(address => bytes32) public hookCodeHash;

    struct Defaults { address feeRecipient; uint16 performanceFeeBps; uint16 creatorShareBps; uint16 partnerShareBps; }
    Defaults public pendingDefaults;
    uint64 public defaultsReadyAt;
    address public pendingHook;
    uint64 public hookReadyAt;
    address public pendingImplementation;
    uint64 public implementationReadyAt;
    address public pendingOwner;
    uint64 public ownerReadyAt;

    uint32 public constant GRACE = 3 days;
    uint16 public constant MAX_PERF_FEE = 2000;
    uint16 public constant MAX_PARTNER_SHARE = 5000;
    /// beforeRemoveLiquidity | afterRemoveLiquidity | afterAddLiquidityReturnsDelta | afterRemoveLiquidityReturnsDelta
    uint160 public constant FORBIDDEN_HOOK_FLAGS = (1 << 9) | (1 << 8) | (1 << 1) | (1 << 0);

    event VaultCreated(
        address indexed vault, bytes32 indexed poolId, address indexed creator, uint8 side, int24 lower, int24 upper,
        address partner, uint8 mode
    );
    event OfficialSet(address indexed vault, bool official);
    event HookAllowed(address indexed hook, bool allowed);
    event ChangeQueued(bytes32 indexed what, uint64 readyAt);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error NotReady();
    error PoolNotInitialized();
    error HookNotAllowed();
    error BadConfig();

    constructor(
        IPoolManager _pm, IStateView _sv, address _launchImpl, address _owner, address _feeRecipient,
        uint16 _perfFeeBps, uint16 _creatorShareBps, uint16 _partnerShareBps, uint256 _defaultCap, uint32 _timelockDelay
    ) {
        if (_owner == address(0) || _feeRecipient == address(0) || _launchImpl.code.length == 0
            || _perfFeeBps > MAX_PERF_FEE || _creatorShareBps > 10_000 || _partnerShareBps > MAX_PARTNER_SHARE
            || _timelockDelay < 1 hours || _timelockDelay > 30 days) revert BadConfig();
        (poolManager, stateView, timelockDelay) = (_pm, _sv, _timelockDelay);
        (owner, launchImplementation, feeRecipient) = (_owner, _launchImpl, _feeRecipient);
        (performanceFeeBps, creatorShareBps, partnerShareBps, defaultCap) =
            (_perfFeeBps, _creatorShareBps, _partnerShareBps, _defaultCap);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ------------------------------------------------------------------ create
    /// @notice Open a single-sided vault. `side` 0 holds currency0 in a range above the price, 1 holds currency1 in
    ///         a range below it. `width` and `offset` (gap from the price) are in ticks, multiples of tickSpacing.
    ///         `mode`: 0 FIXED, 1 LOCK (close when filled), 2 TRAIL (follow the price up), 3 GROW (trail and put the
    ///         proceeds to work on the other side of the price). See PactolusLaunchVaultV52.
    function createLaunchVault(PoolKey calldata key, uint8 side, int24 width, int24 offset, address partner, uint8 mode)
        external
        returns (address vault)
    {
        if (key.hooks != address(0) && !hookUsable(key.hooks)) revert HookNotAllowed();
        int24 ts = key.tickSpacing;
        if (side > 1 || mode > 3 || ts <= 0 || width < ts || width % ts != 0 || offset < 0 || offset % ts != 0) revert BadConfig();
        bytes32 id = keccak256(abi.encode(key));
        (uint160 sqrtP, int24 tick,,) = stateView.getSlot0(id);
        if (sqrtP == 0) revert PoolNotInitialized();

        int24 c = tick / ts * ts;
        if (tick < 0 && c != tick) c -= ts;
        int24 lower;
        int24 upper;
        if (side == 0) { lower = c + ts + offset; upper = lower + width; }
        else { upper = c - offset; lower = upper - width; }
        if (lower < TickMath.MIN_TICK || upper > TickMath.MAX_TICK) revert BadConfig();

        address creator = msg.sender;
        if (partner != address(0)) creator = address(new PactolusSplit(msg.sender, partner, partnerShareBps));

        vault = _clone(launchImplementation);
        vaults.push(vault);
        creatorOf[vault] = msg.sender;
        partnerOf[vault] = partner;
        string memory label = string.concat(_sym(key.currency0), "-", _sym(key.currency1));
        PactolusLaunchVaultV52(payable(vault)).initialize(
            PactolusLaunchVaultV52.Init({
                poolManager: poolManager,
                stateView: stateView,
                key: key,
                side: side,
                mode: mode,
                lower: lower,
                upper: upper,
                owner: owner,
                feeRecipient: feeRecipient,
                creator: creator,
                launcher: msg.sender,
                creatorShareBps: creatorShareBps,
                perfFeeBps: performanceFeeBps,
                cap: defaultCap,
                name: string.concat("Pactolus Launch ", label),
                symbol: string.concat("pL", label)
            })
        );
        emit VaultCreated(vault, id, msg.sender, side, lower, upper, partner, mode);
    }

    /// @notice True when vaults may be opened on pools using `hook`: allowlisted, code unchanged since, and no
    ///         permission that could block or tax liquidity going in or out.
    function hookUsable(address hook) public view returns (bool) {
        return allowedHook[hook] && hook.codehash == hookCodeHash[hook] && hookPermissionsOk(hook);
    }

    /// @notice Uniswap v4 hook permissions are the low 14 bits of the hook's address.
    function hookPermissionsOk(address hook) public pure returns (bool) {
        return uint160(hook) & FORBIDDEN_HOOK_FLAGS == 0;
    }

    function allVaults() external view returns (address[] memory) { return vaults; }
    function vaultCount() external view returns (uint256) { return vaults.length; }

    // ------------------------------------------------------------------ owner: instant
    function setOfficial(address vault, bool on) external onlyOwner {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        official[vault] = on;
        emit OfficialSet(vault, on);
    }

    /// @notice Cap for vaults created from now on (share units); 0 = closed until reviewed (vault owner sets a cap).
    function setDefaultCap(uint256 cap) external onlyOwner { defaultCap = cap; }

    /// @notice Removing a hook only stops new vaults on it; existing vaults keep working and stay withdrawable.
    function removeHook(address hook) external onlyOwner {
        allowedHook[hook] = false;
        emit HookAllowed(hook, false);
    }

    // ------------------------------------------------------------------ owner: timelocked
    function proposeHook(address hook) external onlyOwner {
        if (hook == address(0) || hook.code.length == 0 || !hookPermissionsOk(hook)) revert HookNotAllowed();
        (pendingHook, hookReadyAt) = (hook, _readyAt());
        emit ChangeQueued("hook", hookReadyAt);
    }

    function applyHook() external onlyOwner {
        _ready(hookReadyAt);
        address hook = pendingHook;
        if (!hookPermissionsOk(hook)) revert HookNotAllowed();
        allowedHook[hook] = true;
        hookCodeHash[hook] = hook.codehash;
        (pendingHook, hookReadyAt) = (address(0), 0);
        emit HookAllowed(hook, true);
    }

    function proposeImplementation(address impl) external onlyOwner {
        if (impl.code.length == 0) revert BadConfig();
        (pendingImplementation, implementationReadyAt) = (impl, _readyAt());
        emit ChangeQueued("implementation", implementationReadyAt);
    }

    function applyImplementation() external onlyOwner {
        _ready(implementationReadyAt);
        launchImplementation = pendingImplementation;
        (pendingImplementation, implementationReadyAt) = (address(0), 0);
    }

    function proposeDefaults(Defaults calldata d) external onlyOwner {
        if (d.feeRecipient == address(0) || d.performanceFeeBps > MAX_PERF_FEE || d.creatorShareBps > 10_000
            || d.partnerShareBps > MAX_PARTNER_SHARE) revert BadConfig();
        (pendingDefaults, defaultsReadyAt) = (d, _readyAt());
        emit ChangeQueued("defaults", defaultsReadyAt);
    }

    function applyDefaults() external onlyOwner {
        _ready(defaultsReadyAt);
        Defaults memory d = pendingDefaults;
        (feeRecipient, performanceFeeBps, creatorShareBps, partnerShareBps) =
            (d.feeRecipient, d.performanceFeeBps, d.creatorShareBps, d.partnerShareBps);
        defaultsReadyAt = 0;
    }

    function transferOwnership(address o) external onlyOwner {
        (pendingOwner, ownerReadyAt) = (o, _readyAt());
        emit ChangeQueued("owner", ownerReadyAt);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        _ready(ownerReadyAt);
        emit OwnershipTransferred(owner, pendingOwner);
        (owner, pendingOwner, ownerReadyAt) = (pendingOwner, address(0), 0);
    }

    function _readyAt() internal view returns (uint64) { return uint64(block.timestamp + timelockDelay); }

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
