// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PactolusVaultV3} from "./PactolusVaultV3.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";

/// @notice Holds the vault creation code so the factory stays under the 24,576-byte code limit.
contract PactolusVaultDeployerV3 {
    address public immutable factory = msg.sender;

    function deploy(PactolusVaultV3.Init calldata p) external returns (address) {
        require(msg.sender == factory, "only factory");
        return address(new PactolusVaultV3(p));
    }
}

/// @notice Deploys Pactolus v3 vaults for hookless Uniswap v4 pools (a hook could block withdrawals) and keeps the registry.
///         Changes to the default keeper / fee recipient and to ownership are timelocked.
contract PactolusFactoryV3 {
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    uint32 public immutable timelockDelay;
    PactolusVaultDeployerV3 public immutable deployer;
    address public owner;
    address public keeper;
    address public feeRecipient;
    address[] public vaults;

    address public pendingOwner;
    uint64 public ownerReadyAt;
    address public pendingKeeper;
    address public pendingFeeRecipient;
    uint64 public defaultsReadyAt;

    uint32 public constant GRACE = 3 days;

    event VaultCreated(address indexed vault, bytes32 indexed poolId, int24 lower, int24 upper);
    event ChangeQueued(bytes32 indexed what, uint64 readyAt);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error NotReady();
    error PoolNotInitialized();
    error HookedPool();
    error BadConfig();
    error BadSeed();

    constructor(IPoolManager _pm, IStateView _sv, address _owner, address _keeper, address _feeRecipient, uint32 _timelockDelay) {
        if (_owner == address(0) || _feeRecipient == address(0) || _timelockDelay < 1 hours || _timelockDelay > 30 days) {
            revert BadConfig();
        }
        (poolManager, stateView, owner, keeper, feeRecipient, timelockDelay) =
            (_pm, _sv, _owner, _keeper, _feeRecipient, _timelockDelay);
        deployer = new PactolusVaultDeployerV3();
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    function createVault(
        PoolKey calldata key,
        int24 lower,
        int24 upper,
        uint16 perfFeeBps,
        uint256 cap,
        uint160 seedSqrtPriceX96,
        string calldata name,
        string calldata symbol
    ) external onlyOwner returns (address vault) {
        if (key.hooks != address(0)) revert HookedPool();
        (uint160 sqrtP,,,) = stateView.getSlot0(keccak256(abi.encode(key)));
        if (sqrtP == 0) revert PoolNotInitialized();
        // the vault's reference + anchor start here; must be within 1.5% of the pool (the vault's default band)
        uint256 hi = uint256(sqrtP) * 10_075 / 10_000;
        uint256 lo = uint256(sqrtP) * 9_925 / 10_000;
        if (seedSqrtPriceX96 > hi || seedSqrtPriceX96 < lo) revert BadSeed();
        vault = deployer.deploy(
            PactolusVaultV3.Init({
                poolManager: poolManager,
                stateView: stateView,
                key: key,
                lower: lower,
                upper: upper,
                owner: owner,
                keeper: keeper,
                feeRecipient: feeRecipient,
                perfFeeBps: perfFeeBps,
                cap: cap,
                name: name,
                symbol: symbol,
                timelockDelay: timelockDelay,
                seedSqrtPriceX96: seedSqrtPriceX96
            })
        );
        vaults.push(vault);
        emit VaultCreated(vault, keccak256(abi.encode(key)), lower, upper);
    }

    function allVaults() external view returns (address[] memory) {
        return vaults;
    }

    function proposeDefaults(address _keeper, address _feeRecipient) external onlyOwner {
        if (_feeRecipient == address(0)) revert BadConfig();
        (pendingKeeper, pendingFeeRecipient, defaultsReadyAt) = (_keeper, _feeRecipient, uint64(block.timestamp + timelockDelay));
        emit ChangeQueued("defaults", defaultsReadyAt);
    }

    function applyDefaults() external onlyOwner {
        _ready(defaultsReadyAt);
        (keeper, feeRecipient, defaultsReadyAt) = (pendingKeeper, pendingFeeRecipient, 0);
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
}
