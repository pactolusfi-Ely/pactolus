// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "./interfaces/IUniswapV3.sol";

interface ICreatorFees {
    function claimCreatorFees() external returns (uint256, uint256);
}

/// @title PactolusSplit
/// @notice Immutable two-way splitter used as a vault's `creator` when a launchpad partner brought the vault:
///         the project gets (10_000 - partnerBps) of the creator fees, the partner gets partnerBps.
///         Anyone may call `claim` / `release`; funds can only go to the two fixed payees.
contract PactolusSplit {
    address public immutable project;
    address public immutable partner;
    uint16 public immutable partnerBps;

    event Released(address indexed token, uint256 toProject, uint256 toPartner);

    error BadConfig();
    error TransferFailed();

    constructor(address _project, address _partner, uint16 _partnerBps) {
        if (_project == address(0) || _partner == address(0) || _partnerBps > 10_000) revert BadConfig();
        (project, partner, partnerBps) = (_project, _partner, _partnerBps);
    }

    receive() external payable {}

    /// @notice Pull the creator fees from a vault and pay both payees. `token0`/`token1` are the vault's currencies
    ///         (address(0) = native HYPE).
    function claim(address vault, address token0, address token1) external {
        ICreatorFees(vault).claimCreatorFees();
        release(token0);
        release(token1);
    }

    /// @notice Pay out whatever this splitter holds of `token` (address(0) = native HYPE).
    function release(address token) public {
        uint256 bal = token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
        if (bal == 0) return;
        uint256 toPartner = bal * partnerBps / 10_000;
        uint256 toProject = bal - toPartner;
        _send(token, partner, toPartner);
        _send(token, project, toProject);
        emit Released(token, toProject, toPartner);
    }

    function _send(address t, address to, uint256 v) internal {
        if (v == 0) return;
        bool ok;
        bytes memory r;
        if (t == address(0)) {
            (ok,) = to.call{value: v}("");
        } else {
            (ok, r) = t.call(abi.encodeCall(IERC20.transfer, (to, v)));
        }
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }
}
