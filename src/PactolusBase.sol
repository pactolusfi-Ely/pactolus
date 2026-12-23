// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "./interfaces/IUniswapV3.sol";

/// @title PactolusBase
/// @notice Reentrancy lock and native/ERC20 transfer helpers shared by PactolusStaking and PactolusFeeRouter.
///         No owner, no roles, no settings.
abstract contract PactolusBase {
    uint256 private _lock = 1;

    error Locked();
    error BadConfig();
    error TransferFailed();

    modifier nonReentrant() {
        if (_lock != 1) revert Locked();
        _lock = 2;
        _;
        _lock = 1;
    }

    // address(0) = native HYPE
    function _balOf(address t) internal view returns (uint256) {
        return t == address(0) ? address(this).balance : IERC20(t).balanceOf(address(this));
    }

    function _pull(address t, uint256 v) internal {
        (bool ok, bytes memory r) = t.call(abi.encodeCall(IERC20.transferFrom, (msg.sender, address(this), v)));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool))) || t.code.length == 0) revert TransferFailed();
    }

    function _send(address t, address to, uint256 v) internal {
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
