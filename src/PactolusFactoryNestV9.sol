// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PactolusVaultV9, PactolusVaultV9Base, PactolusVaultV9Module} from "./PactolusVaultV9.sol";
import {PactolusSplit} from "./PactolusSplit.sol";
import {TickMath} from "./lib/TickMath.sol";
import {PoolKey, IPoolManager, IStateView} from "./interfaces/IUniswapV4.sol";

interface ISupply { function totalSupply() external view returns (uint256); }

/// @dev the parts of a Nest pool hook (an ERC-1967 proxy, one per pool) this factory reads
interface INestHook {
    function poolId() external view returns (bytes32);
    function extsload(bytes32 slot) external view returns (bytes32);
}

/// @dev Nest's AVRHookFactory: the pool of every hook it made, 0 for any other address
interface INestHookFactory { function poolIdOf(address hook) external view returns (bytes32); }

/// @notice PactolusVaultV9 vaults on Nest's Uniswap v4 pools on Elysium.
///
///         Every Nest pool has its own hook: an upgradeable ERC-1967 proxy bound to that one pool, whose permissions
///         include afterRemoveLiquidity and the liquidity return deltas. This factory accepts a hook only when:
///           - Nest's own hook factory made it for exactly the pool the vault is opened on (that factory is pinned at
///             deploy; for pools of a later one, deploy this factory again),
///           - its code is Nest's hook proxy (code hash pinned at deploy),
///           - its permission bits are the Nest ones (pinned at deploy),
///           - it reports a hook implementation Pactolus tested (approved through the timelock),
///           - it is bound to exactly the pool the vault is opened on.
///
///         TRUST. The EVM gives a contract no way to read another contract's storage, so the implementation address
///         comes from the hook's own extsload: an honest upgrade shows up here, a dishonest one could hide itself.
///         The authoritative check is therefore off-chain: the keeper reads the proxy's implementation slot from the
///         node (eth_getStorageAt) and calls `guardPause` at once when it is not an approved one. And whoever can
///         upgrade Nest's hook can in the end interfere with withdrawals from Nest's pools, for vaults and for every
///         other liquidity provider alike. Pausing limits new deposits; nothing on-chain can remove that trust.
///
///         Pausing stops deposits, compounding and keeper moves; the vault keeps withdrawals open.
///         The factory is the owner of its vaults: the Pactolus owner manages them through `ownerCall` (exactly the
///         powers a vault owner has), and only the owner can unpause.
contract PactolusFactoryNestV9 {
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    address public immutable implementation;
    address public immutable pricer;
    uint32 public immutable timelockDelay;
    bytes32 public immutable hookProxyCodeHash;
    uint160 public immutable hookFlags;
    INestHookFactory public immutable hookFactory;   // Nest's record of the hooks it made

    bytes32 internal constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    /// @dev where the tested hook implementation keeps its fees: base fee in bits 0-23, highest fee in bits 24-47, in pips
    bytes32 internal constant FEE_SLOT = bytes32(uint256(keccak256("nest.avr.elysium-hook.storage.v4")) + 5);
    uint160 internal constant FLAG_MASK = (1 << 14) - 1;

    address public owner;
    address public keeper;
    address public feeRecipient;
    uint16 public performanceFeeBps;
    uint16 public creatorShareBps;
    uint16 public partnerShareBps = 2000;
    uint256 public defaultCap;
    address public hookImpl;                         // the newest Nest hook implementation Pactolus tested
    mapping(address => bool) public approvedHookImpl; // every implementation vaults may run on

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
    int24 internal constant SWAP_REACH = 50; // ticks: maxSwapImpactBps of a new vault
    int24 internal constant CHECK_BAND = 100; // ticks: how far from the market the price check lets the slow price be held

    /// @notice price check of a pair, given to vaults opened from then on, in place of `priceCheck`
    address public immutable priceCheck; // the check every other vault gets (PactolusCheckV9)
    mapping(address => mapping(address => address)) public oracleFor; // currency0 => currency1 => oracle
    struct PendingOracle { address currency0; address currency1; address oracle; uint64 readyAt; }
    PendingOracle public pendingOracle;

    event VaultCreated(address indexed vault, bytes32 indexed poolId, address indexed creator, int24 lower, int24 upper);
    event OfficialSet(address indexed vault, bool official);
    event ChangeQueued(bytes32 indexed what, uint64 readyAt);
    event OwnershipTransferred(address indexed from, address indexed to);
    event HookImplApproved(address indexed impl);
    event HookImplRemoved(address indexed impl);
    event KeeperRevoked();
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
    /// @param _hookFactory Nest's AVRHookFactory; it must know `_refHook`
    constructor(
        IPoolManager _pm, IStateView _sv, address _impl, address _pricer, address _owner, address _keeper, address _feeRecipient,
        uint16 _perfFeeBps, uint16 _creatorShareBps, uint256 _defaultCap, uint32 _timelockDelay, address _refHook, address _priceCheck,
        address _hookFactory
    ) {
        if (_owner == address(0) || _feeRecipient == address(0) || _impl.code.length == 0 || _pricer.code.length == 0
            || _refHook.code.length == 0 || _perfFeeBps > MAX_PERF_FEE || _creatorShareBps > 10_000
            || _timelockDelay < 1 hours || _timelockDelay > 30 days || _priceCheck.code.length == 0) revert BadConfig();
        priceCheck = _priceCheck;
        address hi = hookImplOf(_refHook);
        if (hi.code.length == 0) revert BadConfig();
        bytes32 refId = INestHookFactory(_hookFactory).poolIdOf(_refHook);
        if (refId == 0 || refId != INestHook(_refHook).poolId()) revert BadConfig();
        hookFactory = INestHookFactory(_hookFactory);
        (poolManager, stateView, implementation, pricer, timelockDelay) = (_pm, _sv, _impl, _pricer, _timelockDelay);
        (hookProxyCodeHash, hookFlags, hookImpl) = (_refHook.codehash, uint160(_refHook) & FLAG_MASK, hi);
        (owner, keeper, feeRecipient) = (_owner, _keeper, _feeRecipient);
        (performanceFeeBps, creatorShareBps, defaultCap) = (_perfFeeBps, _creatorShareBps, _defaultCap);
        approvedHookImpl[hi] = true;
        emit HookImplApproved(hi);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ------------------------------------------------------------------ create
    /// @notice Open a vault. `width` = total range width in ticks (a multiple of 2 * tickSpacing, at least 4x and above
    ///         (50 + tickSpacing) / 0.35).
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
        if (ts <= 0 || width < 4 * ts || width > 20_000 || width % (2 * ts) != 0) revert BadConfig();
        // the edges, where a rebalance is allowed, lie further from the centre than its swap may reach (vault default) with the
        // centre as far from the market as the price check allows. In a narrower range moves could undo each other, at the
        // holders' cost
        if (width * 35 / 100 <= SWAP_REACH + CHECK_BAND + ts) revert BadConfig();
        _fits(key.currency0);
        _fits(key.currency1);

        int24 c = tick / ts * ts;
        if (tick < 0 && c != tick) c -= ts;
        int24 lower = c - width / 2;
        if (lower < TickMath.MIN_TICK || lower + width > TickMath.MAX_TICK) revert BadConfig();

        address oracle = oracleFor[key.currency0][key.currency1];
        vault = _clone(implementation);
        vaultFor[id][width] = vault;
        creatorOf[vault] = msg.sender;
        partnerOf[vault] = partner;
        if (vaults.length == 0) delete pendingOracle; // it was queued without the timelock, which counts from here on
        address creatorPayee = partner == address(0) ? msg.sender : address(new PactolusSplit(msg.sender, partner, partnerShareBps));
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
                creator: creatorPayee,
                creatorShareBps: creatorShareBps,
                perfFeeBps: performanceFeeBps,
                cap: defaultCap,
                name: string.concat("Pactolus Nest ", label),
                symbol: string.concat("pN", label),
                timelockDelay: timelockDelay,
                seedSqrtPriceX96: sqrtP,
                pricer: pricer,
                oracle: oracle == address(0) ? priceCheck : oracle
            })
        );
        emit VaultCreated(vault, id, msg.sender, lower, lower + width);
    }

    // ------------------------------------------------------------------ hook checks
    /// @notice The implementation the hook itself reports (through its own extsload, see TRUST above); 0 if unreadable.
    function hookImplOf(address hook) public view returns (address) {
        if (hook.code.length == 0) return address(0);
        (bool ok, bytes memory r) = hook.staticcall{gas: 50_000}(abi.encodeCall(INestHook.extsload, (IMPL_SLOT)));
        if (!ok || r.length != 32) return address(0);
        return address(uint160(uint256(abi.decode(r, (bytes32)))));
    }

    /// @notice True when `hook` was made by Nest's hook factory for pool `id` and runs the tested implementation. Only the
    ///         factory's record proves where a hook comes from: everything else here anybody can copy.
    function hookUsable(address hook, bytes32 id) public view returns (bool) {
        if (hook == address(0) || hook.codehash != hookProxyCodeHash || uint160(hook) & FLAG_MASK != hookFlags) return false;
        if (hookFactory.poolIdOf(hook) != id) return false;
        if (!approvedHookImpl[hookImplOf(hook)]) return false;
        (bool ok, bytes memory r) = hook.staticcall{gas: 50_000}(abi.encodeCall(INestHook.poolId, ()));
        return ok && r.length == 32 && abi.decode(r, (bytes32)) == id;
    }

    /// @notice True when the vault's hook no longer runs the tested implementation (the keeper / anyone should pause).
    function hookChanged(address vault) public view returns (bool) {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        return !approvedHookImpl[hookImplOf(PactolusVaultV9(payable(vault)).hooks())];
    }

    /// @notice The highest fee the vault's hook may take from a swap, in pips (it charges more the faster the price moves);
    ///         1e6 when it cannot be read. PactolusExitsV9 asks this before it accepts an order.
    function swapFeeOf(address vault) external view returns (uint256 pips) {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        (bool ok, bytes memory r) = PactolusVaultV9(payable(vault)).hooks().staticcall{gas: 50_000}(abi.encodeCall(INestHook.extsload, (FEE_SLOT)));
        uint256 word = ok && r.length == 32 ? abi.decode(r, (uint256)) : 0;
        pips = word == 0 ? 1e6 : uint24(word >> 24); // a highest fee of 0 is a fee too
    }

    /// @notice Anyone: pause a vault whose Nest hook was upgraded to an untested implementation. Withdrawals stay open.
    function pauseIfHookChanged(address vault) external {
        if (!hookChanged(vault)) revert HookUnchanged();
        if (!PactolusVaultV9(payable(vault)).paused()) PactolusVaultV9Module(payable(vault)).setPaused(true);
        emit PausedForHookChange(vault, hookImplOf(PactolusVaultV9(payable(vault)).hooks()));
    }

    /// @notice Keeper or owner: pause at once, e.g. when the node shows an implementation that is not approved. It can
    ///         only stop deposits and keeper moves; only the owner can unpause.
    function guardPause(address vault) external {
        if (msg.sender != owner && msg.sender != keeper) revert NotOwner();
        if (creatorOf[vault] == address(0)) revert BadConfig();
        PactolusVaultV9Module(payable(vault)).setPaused(true);
        emit PausedForHookChange(vault, hookImplOf(PactolusVaultV9(payable(vault)).hooks()));
    }

    function allVaults() external view returns (address[] memory) { return vaults; }
    function vaultCount() external view returns (uint256) { return vaults.length; }

    // ------------------------------------------------------------------ owner
    /// @notice Manage a vault as its owner (cap, pause, keeper, fee recipient, params, ...). Same powers a V8 vault
    ///         owner has, but for two: unpausing a vault whose hook changed is refused until that implementation is
    ///         approved, and a vault cannot be handed to another owner, where nothing here could pause it any more.
    function ownerCall(address vault, bytes calldata data) external onlyOwner returns (bytes memory) {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        if (bytes4(data) == PactolusVaultV9Module.setPaused.selector && !abi.decode(data[4:], (bool)) && hookChanged(vault)) {
            revert HookNotAllowed();
        }
        if (bytes4(data) == PactolusVaultV9Module.transferOwnership.selector) revert BadConfig();
        (bool ok, bytes memory r) = vault.call(data);
        if (!ok) revert CallFailed(r);
        return r;
    }

    function setOfficial(address vault, bool on) public onlyOwner {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        official[vault] = on;
        emit OfficialSet(vault, on);
    }

    /// @notice Open a vault and make it official in one step, so that it can be no other one.
    function createOfficial(PoolKey calldata key, int24 width) external returns (address vault) {
        vault = createVaultFor(key, width, address(0));
        setOfficial(vault, true);
    }

    function setDefaultCap(uint256 cap) external onlyOwner { defaultCap = cap; }

    /// @notice After Nest upgrades its hook and Pactolus re-tests it: approve the new implementation (timelocked). The tests
    ///         include that it keeps its fees where `swapFeeOf` reads them.
    function proposeHookImpl(address impl) external onlyOwner {
        if (impl.code.length == 0) revert BadConfig();
        (pendingHookImpl, hookImplReadyAt) = (impl, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued("hookImpl", hookImplReadyAt);
    }

    function applyHookImpl() external onlyOwner {
        _ready(hookImplReadyAt);
        hookImpl = pendingHookImpl;
        approvedHookImpl[hookImpl] = true;
        (pendingHookImpl, hookImplReadyAt) = (address(0), 0);
        emit HookImplApproved(hookImpl);
    }

    /// @notice Withdraw an approval at once: new vaults are refused and running ones can be paused by anyone.
    function removeHookImpl(address impl) external onlyOwner {
        approvedHookImpl[impl] = false;
        emit HookImplRemoved(impl);
    }

    /// @notice Another price check for new vaults on a pair (0 = back to `priceCheck`): timelocked once a vault exists.
    ///         A change still waiting when the first one is created is dropped.
    ///         Existing vaults keep theirs; a vault's own check changes only through the vault's timelock.
    function proposeOracle(address c0, address c1, address oracle) external onlyOwner {
        if (c0 >= c1 || (oracle != address(0) && oracle.code.length == 0)) revert BadConfig();
        pendingOracle = PendingOracle(c0, c1, oracle, uint64(block.timestamp + (vaults.length == 0 ? 0 : timelockDelay)));
        emit ChangeQueued("oracle", pendingOracle.readyAt);
    }

    function applyOracle() external onlyOwner {
        PendingOracle memory p = pendingOracle;
        _ready(p.readyAt);
        delete pendingOracle;
        oracleFor[p.currency0][p.currency1] = p.oracle;
    }

    /// @notice Safety: take the keeper's role in this factory away at once (`guardPause`, and the keeper of new vaults). The
    ///         vaults keep theirs: revoke it there too, through `ownerCall`. A new one comes with proposeDefaults; queued
    ///         defaults that name the same key are dropped, or they would bring it back.
    function revokeKeeper() external onlyOwner {
        if (pending.keeper == keeper) defaultsReadyAt = 0;
        keeper = address(0);
        emit KeeperRevoked();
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

    /// @dev Uniswap v4 cannot pay out fees above int128: a token with a larger supply could block withdrawals
    function _fits(address token) internal view {
        if (token != address(0) && ISupply(token).totalSupply() > uint128(type(int128).max)) revert BadConfig();
    }

    /// @dev token symbol for the share name; never reverts (weird tokens get "?")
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
