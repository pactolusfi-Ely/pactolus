// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PactolusVault} from "./PactolusVault.sol";
import {PoolKey, IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";

/// @notice Deploys Pactolus vaults for Uniswap v4 pools and keeps the registry the site and keeper read.
contract PactolusFactory {
    IPoolManager public immutable poolManager;
    IStateView public immutable stateView;
    address public owner;
    address public keeper;
    address public feeRecipient;
    address[] public vaults;

    event VaultCreated(address indexed vault, bytes32 indexed poolId, int24 lower, int24 upper);

    error NotOwner();
    error PoolNotInitialized();
    error HookedPool();

    constructor(IPoolManager _pm, IStateView _sv, address _owner, address _keeper, address _feeRecipient) {
        (poolManager, stateView, owner, keeper, feeRecipient) = (_pm, _sv, _owner, _keeper, _feeRecipient);
    }

    /// @param allowHooks hooked pools can tax or block liquidity changes; only allow ones that were reviewed
    function createVault(
        PoolKey calldata key,
        int24 lower,
        int24 upper,
        uint16 perfFeeBps,
        uint256 cap,
        bool allowHooks,
        string calldata name,
        string calldata symbol
    ) external returns (address vault) {
        if (msg.sender != owner) revert NotOwner();
        if (key.hooks != address(0) && !allowHooks) revert HookedPool();
        (uint160 sqrtP,,,) = stateView.getSlot0(keccak256(abi.encode(key)));
        if (sqrtP == 0) revert PoolNotInitialized();
        vault = address(
            new PactolusVault(
                PactolusVault.Init({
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
                    symbol: symbol
                })
            )
        );
        vaults.push(vault);
        emit VaultCreated(vault, keccak256(abi.encode(key)), lower, upper);
    }

    function allVaults() external view returns (address[] memory) {
        return vaults;
    }

    function setDefaults(address _keeper, address _feeRecipient) external {
        if (msg.sender != owner) revert NotOwner();
        (keeper, feeRecipient) = (_keeper, _feeRecipient);
    }

    function setOwner(address o) external {
        if (msg.sender != owner) revert NotOwner();
        owner = o;
    }
}
