// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IPoolManager, PoolKey, SwapParams} from "../src/FeeBox.sol";
import {IERC20} from "../src/FeeRoad.sol";

/// A TEST TOOL for the trial on Elysium's testnet: trades its owner's test money back and forth, so that a test pool earns real fees.
contract TestTrader {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    address immutable owner = msg.sender;

    constructor() {
        require(block.chainid == 99801);
    }

    receive() external payable {}

    /// n times down to `low` and up to `high` (square root prices), then to `end`
    function swing(PoolKey calldata k, uint256 n, uint160 low, uint160 high, uint160 end) external {
        require(msg.sender == owner);
        PM.unlock(abi.encode(k, n, low, high, end));
    }

    function out(address usdc) external {
        require(msg.sender == owner);
        IERC20(usdc).transfer(owner, IERC20(usdc).balanceOf(address(this)));
        (bool ok,) = owner.call{value: address(this).balance}("");
        require(ok);
    }

    function unlockCallback(bytes calldata d) external returns (bytes memory) {
        require(msg.sender == address(PM));
        (PoolKey memory k, uint256 n, uint160 low, uint160 high, uint160 end) =
            abi.decode(d, (PoolKey, uint256, uint160, uint160, uint160));
        (int256 a, int256 b) = (0, 0);
        for (uint256 i; i < n; i++) {
            (a, b) = _to(k, true, low, a, b);
            (a, b) = _to(k, false, high, a, b);
        }
        if (end != high) (a, b) = _to(k, true, end, a, b);
        if (a < 0) PM.settle{value: uint256(-a)}();
        else if (a > 0) PM.take(address(0), address(this), uint256(a));
        if (b < 0) {
            (bool ok,) = address(PM).call(abi.encodeWithSignature("sync(address)", k.currency1));
            require(ok && IERC20(k.currency1).transfer(address(PM), uint256(-b)));
            PM.settle();
        } else if (b > 0) {
            PM.take(k.currency1, address(this), uint256(b));
        }
        return "";
    }

    function _to(PoolKey memory k, bool down, uint160 limit, int256 a, int256 b) internal returns (int256, int256) {
        int256 x = PM.swap(k, SwapParams(down, -1e24, limit), "");
        return (a + int128(x >> 128), b + int128(x));
    }
}
