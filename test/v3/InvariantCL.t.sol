// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {CLHandler} from "./CLHandler.sol";

/// Random sequences of deposits, withdrawals, trades, keeper calls, admin fee changes and waiting around one CL vault.
contract InvariantCLTest is Test {
    CLHandler h;

    function setUp() public {
        // the live pool code and its libraries, without a fork: random runs would otherwise wait for the RPC
        address[5] memory a = [0x29cd8852FF040CfE74fb20277A121eD1293AFb41, 0xD329b88BA62483918c3F6c9421178345cF9EEBc2, 0x154FBF94559c46C47C49E0b3C1bC1132D423927e,
            0xDa5865c151F966Bfc8a2d3ddD79ca5Eb73A5a34c, 0x9401487aA2ee7e2A3AFEe84CbDC7c59217f564c5];
        for (uint256 i; i < 5; i++) {
            bytes memory code = vm.rpc(vm.rpcUrl("elysium"), "eth_getCode", string.concat('["', vm.toString(a[i]), '","latest"]'));
            vm.etch(a[i], code);
        }
        h = new CLHandler();
        h.start();
        targetContract(address(h));
        bytes4[] memory off = new bytes4[](4);
        (off[0], off[1], off[2], off[3]) = (CLHandler.start.selector, CLHandler.uniswapV3MintCallback.selector, CLHandler.everyoneLeaves.selector, CLHandler.uniswapV3SwapCallback.selector);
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
        console2.log("one-token exits / claims", h.rescues(), h.claims());
        console2.log("rebalances / redeploys / posts", h.rebalances(), h.redeploys(), h.posts());
    }
}
