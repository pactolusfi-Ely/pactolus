// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PactolusVaultV2} from "./PactolusVaultV2.sol";
import {PoolKey, IPoolManager, IStateView} from "./interfaces/IUniswapV4.sol";

/// @notice Holds the vault's creation code so the factory itself stays under the 24,576-byte code limit.
///         Created by the factory in its constructor; only that factory can deploy through it.
contract PactolusVaultDeployer {
    address public immutable factory = msg.sender;

    function deploy(PactolusVaultV2.Init calldata p) external returns (address) {
        require(msg.sender == factory, "only factory");
        return address(new PactolusVaultV2(p));
    }
}

/// @notice Deploys Pactolus v2 vaults for Uniswap v4 pools and keeps the registry the site and keeper read.
///         Two-step ownership; vaults inherit owner / keeper / fee recipient / timelock at creation.
contract PactolusFactoryV2 {
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    uint32 public immutable timelockDelay;
    PactolusVaultDeployer public immutable deployer;
    address public owner;
    address public pendingOwner;
    address public keeper;
    address public feeRecipient;
    address[] public vaults;

    event VaultCreated(address indexed vault, bytes32 indexed poolId, int24 lower, int24 upper);
    event OwnershipTransferStarted(address indexed from, address indexed to);
    event OwnershipTransferred(address indexed from, address indexed to);

    error NotOwner();
    error PoolNotInitialized();
    error HookedPool();
    error BadConfig();

    constructor(IPoolManager _pm, IStateView _sv, address _owner, address _keeper, address _feeRecipient, uint32 _timelockDelay) {
        if (_owner == address(0) || _feeRecipient == address(0) || _timelockDelay < 1 hours || _timelockDelay > 30 days) {
            revert BadConfig();
        }
        (poolManager, stateView, owner, keeper, feeRecipient, timelockDelay) =
            (_pm, _sv, _owner, _keeper, _feeRecipient, _timelockDelay);
        deployer = new PactolusVaultDeployer();
    }

    /// @param allowHooks hooked pools can tax or block liquidity changes; only allow ones that were reviewed
    function createVault(
        PoolKey calldata key,
        int24 lower,
        int24 upper,
        uint16 perfFeeBps,
        uint256 cap,
        bool allowHooks,
        int24 minRangeWidth,
        string calldata name,
        string calldata symbol
    ) external returns (address vault) {
        if (msg.sender != owner) revert NotOwner();
        if (key.hooks != address(0) && !allowHooks) revert HookedPool();
        (uint160 sqrtP,,,) = stateView.getSlot0(keccak256(abi.encode(key)));
        if (sqrtP == 0) revert PoolNotInitialized();
        vault = deployer.deploy(
                PactolusVaultV2.Init({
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
                    minRangeWidth: minRangeWidth
                })
        );
        vaults.push(vault);
        emit VaultCreated(vault, keccak256(abi.encode(key)), lower, upper);
    }

    function allVaults() external view returns (address[] memory) {
        return vaults;
    }

    function setDefaults(address _keeper, address _feeRecipient) external {
        if (msg.sender != owner) revert NotOwner();
        if (_feeRecipient == address(0)) revert BadConfig();
        (keeper, feeRecipient) = (_keeper, _feeRecipient);
    }

    function transferOwnership(address o) external {
        if (msg.sender != owner) revert NotOwner();
        pendingOwner = o;
        emit OwnershipTransferStarted(owner, o);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        emit OwnershipTransferred(owner, pendingOwner);
        (owner, pendingOwner) = (pendingOwner, address(0));
    }
}
