// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {V9Handler} from "./V9Handler.sol";

/// Random sequences of deposits, withdrawals, trades, keeper calls and waiting around one V9 vault.
/// forge-config: default.invariant.runs = 200
/// forge-config: default.invariant.depth = 60
contract InvariantV9Test is Test {
    V9Handler h;

    function setUp() public {
        // the live pool contracts, without a fork: random runs would otherwise wait for the RPC on every slot
        address[2] memory a = [0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1, 0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE];
        for (uint256 i; i < 2; i++) {
            bytes memory code = vm.rpc(vm.rpcUrl("elysium"), "eth_getCode", string.concat('["', vm.toString(a[i]), '","latest"]'));
            vm.etch(a[i], code);
        }
        h = new V9Handler();
        h.start();
        targetContract(address(h));
        bytes4[] memory off = new bytes4[](3);
        (off[0], off[1], off[2]) = (V9Handler.start.selector, V9Handler.unlockCallback.selector, V9Handler.everyoneLeaves.selector);
        excludeSelector(FuzzSelector(address(h), off));
    }

    /// forge-config: default.invariant.runs = 200
    /// forge-config: default.invariant.depth = 60
    function invariant_holdersAreNeverWorseOff() public view {
        assertTrue(h.rules(), h.broken());
    }

    function afterInvariant() public {
        assertTrue(h.everyoneLeaves(), "someone could not leave");
        console2.log("deposits / refused / withdrawals", h.deposits(), h.refused(), h.withdrawals());
        console2.log("rebalances / redeploys / posts", h.rebalances(), h.redeploys(), h.posts());
    }
}
