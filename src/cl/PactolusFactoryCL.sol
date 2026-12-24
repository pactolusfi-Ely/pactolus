// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PactolusVaultCL} from "./PactolusVaultCL.sol";
import {PactolusMathCL} from "./PactolusMathCL.sol";
import {PoolAverage} from "./PoolAverage.sol";
import {IRamsesV3Pool, IRamsesV3Factory} from "./IRamsesV3.sol";

/// @title PactolusFactoryCL
/// @notice Opens PactolusVaultCL vaults, only by the owner and only on pools that were reviewed and announced behind a
///         timelock. The pool must come from the one Ramses V3 factory fixed here, its code must be the one that was
///         announced, and it must keep enough price history for a 30-minute average.
///         Every vault gets a price check, the one the second key posts to (PactolusCheckV9): `priceCheck`, or the one its
///         pair has of its own (`oracleFor`). A vault can move to another one only through its own timelock. Until that key
///         has posted a price, a vault takes no deposit.
///         Pools with fee-on-transfer, rebasing or callback tokens must not be approved.
contract PactolusFactoryCL {
    IRamsesV3Factory public immutable poolFactory;
    address public immutable wrappedNative;
    address public immutable implementation; // PactolusVaultCL; every vault is an EIP-1167 clone of it
    address public immutable priceCheck;     // PactolusCheckV9
    uint256 public immutable timelockDelay;
    uint256 public constant GRACE = 3 days;
    uint16 public constant MAX_SEED_DEVIATION_BPS = 100;

    address public owner;
    address public pendingOwner;
    uint256 public ownerReadyAt;
    mapping(address => bool) public allowedPool;
    mapping(address => uint256) public poolReadyAt;
    mapping(address => bytes32) public poolCodeHash; // as announced
    address[] public vaults;
    mapping(address => mapping(int24 => address)) public vaultFor; // pool => width => vault, the latest one
    mapping(address => address) public creatorOf;
    mapping(address => bool) public official; // vaults Pactolus runs: each one from the moment it is made, until it is retired

    /// @notice price check of a pair, given to vaults opened from then on, in place of `priceCheck`
    mapping(address => mapping(address => address)) public oracleFor; // token0 => token1 => check
    struct PendingOracle { address token0; address token1; address oracle; uint256 readyAt; }
    PendingOracle public pendingOracle;

    event PoolProposed(address indexed pool, uint256 readyAt);
    event PoolAllowed(address indexed pool, bool allowed);
    event VaultCreated(address indexed vault, bytes32 indexed pool, address indexed creator, int24 lower, int24 upper); // as in PactolusFactoryV9
    event OfficialSet(address indexed vault, bool official);
    event OracleProposed(address indexed token0, address indexed token1, address oracle, uint256 readyAt);
    event OwnerProposed(address indexed owner, uint256 readyAt);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error NotReady();
    error BadPool();
    error BadPrice();
    error BadConfig();

    constructor(IRamsesV3Factory _poolFactory, address _wrappedNative, address _implementation, address _priceCheck, address _owner, uint256 _timelockDelay) {
        if (address(_poolFactory).code.length == 0 || _implementation.code.length == 0 || _priceCheck.code.length == 0
            || _owner == address(0) || _timelockDelay < 1 days || _timelockDelay > 30 days) {
            revert BadConfig();
        }
        (poolFactory, wrappedNative, implementation) = (_poolFactory, _wrappedNative, _implementation);
        (priceCheck, owner, timelockDelay) = (_priceCheck, _owner, _timelockDelay);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    function proposePool(address pool) external onlyOwner {
        IRamsesV3Pool p = IRamsesV3Pool(pool);
        if (pool == address(0) || poolFactory.getPool(p.token0(), p.token1(), p.tickSpacing()) != pool) revert BadPool();
        (poolReadyAt[pool], poolCodeHash[pool]) = (block.timestamp + timelockDelay, pool.codehash);
        allowedPool[pool] = false; // announced again: reviewed again
        emit PoolProposed(pool, poolReadyAt[pool]);
    }

    function applyPool(address pool) external onlyOwner {
        _ready(poolReadyAt[pool]);
        delete poolReadyAt[pool];
        allowedPool[pool] = true;
        emit PoolAllowed(pool, true);
    }

    /// @notice Also cancels a proposal. Existing vaults keep working.
    function removePool(address pool) external onlyOwner {
        delete poolReadyAt[pool];
        allowedPool[pool] = false;
        emit PoolAllowed(pool, false);
    }

    /// @notice Opens a vault that is official at once, in one step, so that it can be no other one.
    /// @param p `p.oracle` is the check of the pair (checkFor). With `p.cap` 0 the vault stays closed until its owner sets a cap.
    ///        `p.seedSqrtPriceX96`: the market price from outside the pool. It becomes the vault's first anchor, so
    ///        the pool price and the pool's 30-minute average must both be within 1% of it.
    function createVault(PactolusVaultCL.Init calldata p) external onlyOwner returns (PactolusVaultCL vault) {
        if (!allowedPool[address(p.pool)] || address(p.pool).codehash != poolCodeHash[address(p.pool)]
            || !PoolAverage.historyOk(p.pool)) revert BadPool();
        if (p.wrappedNative != wrappedNative || p.oracle != checkFor(p.pool.token0(), p.pool.token1()) || p.timelockDelay != timelockDelay) revert BadConfig();
        vault = PactolusVaultCL(payable(_clone(implementation)));
        vault.initialize(p);
        (uint160 sp,) = vault.sqrtPrice();
        PactolusMathCL math = vault.math();
        if (!math.within(p.seedSqrtPriceX96, sp, MAX_SEED_DEVIATION_BPS)
            || !math.within(p.seedSqrtPriceX96, vault.twapSqrtPrice(), MAX_SEED_DEVIATION_BPS)) revert BadPrice();
        vaults.push(address(vault));
        (vaultFor[address(p.pool)][p.rangeWidth], creatorOf[address(vault)]) = (address(vault), msg.sender);
        emit VaultCreated(address(vault), bytes32(uint256(uint160(address(p.pool)))), msg.sender, vault.lower(), vault.upper());
        setOfficial(address(vault), true);
    }

    function vaultCount() external view returns (uint256) { return vaults.length; }
    function allVaults() external view returns (address[] memory) { return vaults; }

    /// @notice A retired vault gets no more prices from the second key: it takes no deposits, everybody can leave.
    function setOfficial(address vault, bool on) public onlyOwner {
        if (creatorOf[vault] == address(0)) revert BadConfig();
        official[vault] = on;
        emit OfficialSet(vault, on);
    }

    /// @notice The price check a new vault on this pair gets.
    function checkFor(address token0, address token1) public view returns (address own) {
        own = oracleFor[token0][token1];
        if (own == address(0)) own = priceCheck;
    }

    /// @notice Another price check for new vaults on a pair (0 = back to `priceCheck`): timelocked once there has been a
    ///         vault. Existing vaults keep theirs; a vault's own check changes only through the vault's timelock.
    function proposeOracle(address token0, address token1, address oracle) external onlyOwner {
        if (token0 >= token1 || (oracle != address(0) && oracle.code.length == 0)) revert BadConfig();
        pendingOracle = PendingOracle(token0, token1, oracle, block.timestamp + (vaults.length == 0 ? 0 : timelockDelay));
        emit OracleProposed(token0, token1, oracle, pendingOracle.readyAt);
    }

    function applyOracle() external onlyOwner {
        PendingOracle memory p = pendingOracle;
        _ready(p.readyAt);
        delete pendingOracle;
        oracleFor[p.token0][p.token1] = p.oracle;
    }

    /// @notice Takes effect after the timelock, when the new owner accepts. address(0) cancels.
    function transferOwnership(address o) external onlyOwner {
        (pendingOwner, ownerReadyAt) = (o, block.timestamp + timelockDelay);
        emit OwnerProposed(o, ownerReadyAt);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        _ready(ownerReadyAt);
        emit OwnershipTransferred(owner, msg.sender);
        (owner, pendingOwner, ownerReadyAt) = (msg.sender, address(0), 0);
    }

    function _ready(uint256 at) internal view {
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
}
