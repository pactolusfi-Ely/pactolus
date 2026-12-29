// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {OpenCheck} from "./OpenCheck.sol";
import {PlainToken, IPoolInit} from "./V9Handler.sol";
import {PactolusVaultV9, PactolusVaultV9Module} from "../../src/PactolusVaultV9.sol";
import {PactolusFactoryV9} from "../../src/PactolusFactoryV9.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {PoolKey, IPoolManager, IStateView} from "../../src/interfaces/IUniswapV4.sol";

/// a token whose symbol() answers with bytes of our choice
contract OddSymbol {
    bytes answer;
    constructor(bytes memory a) { answer = a; }
    function decimals() external pure returns (uint8) { return 18; }
    function balanceOf(address) external pure returns (uint256) { return 0; }
    function symbol() external view { bytes memory a = answer; assembly { return(add(a, 32), mload(a)) } }
}

/// What the official factory accepts: names, widths, hooks, and which price check a pair gets.
contract FactoriesV9ForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);

    PactolusFactoryV9 f;
    address owner = makeAddr("owner");
    address x;
    address y;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        f = new PactolusFactoryV9(PM, SV, address(new PactolusVaultV9(address(new PactolusVaultV9Module()))), address(new PactolusMathV9(30)),
            owner, makeAddr("keeper"), makeAddr("treasury"), 1000, 2500, 0, 1 days, new address[](0), address(new OpenCheck()));
        (x, y) = _sorted(address(new PlainToken("X")), address(new PlainToken("Y")));
    }

    function _sorted(address a, address b) internal pure returns (address, address) { return a < b ? (a, b) : (b, a); }

    function _pool(address a, address b, uint24 fee, int24 ts) internal returns (PoolKey memory k) {
        k = PoolKey(a, b, fee, ts, address(0));
        IPoolInit(address(PM)).initialize(k, uint160(1 << 96));
    }

    function test_unreadableNamesDoNotStopAVault() public {
        bytes[6] memory answers = [
            abi.encode(uint256(1 << 200), uint256(3)),               // offset far outside
            abi.encode(uint256(32), type(uint256).max),              // length far outside
            abi.encode(uint256(32), uint256(33), bytes32("abc")),    // one byte short
            abi.encode(bytes32("MKR"), bytes32(0)),                  // bytes32 and something
            abi.encode(uint256(64), uint256(0), uint256(3), bytes32("abc")),
            abi.encode(uint256(32), uint256(0))                      // empty
        ];
        for (uint256 i; i < 6; i++) {
            address odd = address(new OddSymbol(answers[i]));
            (address a, address b) = _sorted(odd, x);
            PactolusVaultV9 v = PactolusVaultV9(payable(f.createVault(_pool(a, b, 3000, 60), 1200)));
            string memory name = PlainToken(x).symbol();
            assertEq(v.symbol(), a == odd ? string.concat("p?-", name) : string.concat("p", name, "-?"));
        }
    }

    function test_widthsFitTheSpacing() public {
        PoolKey memory one = _pool(x, y, 100, 1);
        PoolKey memory ten = _pool(x, y, 500, 10);
        PoolKey memory sixty = _pool(x, y, 3000, 60);
        vm.expectRevert(PactolusFactoryV9.BadConfig.selector); f.createVault(one, 201); // no centre on a tick
        vm.expectRevert(PactolusFactoryV9.BadConfig.selector); f.createVault(ten, 230);
        // the edges must lie further from the centre than the swap of a rebalance may reach
        vm.expectRevert(PactolusFactoryV9.BadConfig.selector); f.createVault(one, 146);
        vm.expectRevert(PactolusFactoryV9.BadConfig.selector); f.createVault(ten, 160);
        vm.expectRevert(PactolusFactoryV9.BadConfig.selector); f.createVault(sixty, 240);
        f.createVault(one, 150);
        f.createVault(ten, 180);
        PactolusVaultV9 v = PactolusVaultV9(payable(f.createVault(sixty, 360)));
        assertEq(v.upper() - v.lower(), 360);
        assertGt(v.upper() - v.lower(), 2 * (v.edgeTicks() + int24(uint24(v.maxSwapImpactBps())) + 60));
    }

    function test_hookMustKeepItsCodeUntilItIsAllowed() public {
        address hook = address(uint160(0x1234 << 16));
        vm.etch(hook, hex"6000");
        vm.startPrank(owner);
        f.proposeHook(hook);
        assertEq(f.pendingHookCodeHash(), hook.codehash);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.etch(hook, hex"6001");
        vm.expectRevert(PactolusFactoryV9.HookNotAllowed.selector);
        f.applyHook();
        assertFalse(f.allowedHook(hook));
        vm.etch(hook, hex"6000");
        f.applyHook();
        assertTrue(f.allowedHook(hook));
        assertEq(f.pendingHookCodeHash(), 0);
        vm.stopPrank();
    }

    /// what was queued while there was no timelock is not applied after it has started
    function test_firstOfficialVaultDropsAQueuedCheck() public {
        PoolKey memory k = _pool(x, y, 3000, 60);
        address other = address(new OpenCheck());
        vm.startPrank(owner);
        f.proposeOracle(x, y, other);
        f.createOfficial(k, 1200);
        vm.expectRevert(PactolusFactoryV9.NotReady.selector);
        f.applyOracle();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        vm.expectRevert(PactolusFactoryV9.NotReady.selector);
        f.applyOracle();
        // a later one waits, and further official vaults leave it alone
        f.proposeOracle(x, y, other);
        f.createOfficial(k, 2400);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        f.applyOracle();
        assertEq(f.oracleFor(x, y), other);
        vm.stopPrank();
    }
}
