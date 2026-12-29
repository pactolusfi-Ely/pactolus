// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {DeployExitsV9} from "../script/DeployExitsV9.s.sol";
import {DeployFeeRouterV3} from "../script/DeployFeeRouterV3.s.sol";
import {PactolusFeeRouterV3} from "../src/PactolusFeeRouterV3.sol";
import {IPoolManager, IStateView} from "../src/interfaces/IUniswapV4.sol";

/// the checks of the two deploy scripts, on a mainnet fork
contract DeployPeripheryChecksTest is Test {
    address constant OWNER = 0x597FB5287704F05Fe9A658382E06C75233483054;
    address constant FACTORY_V8 = 0xd3D4CA4Bc6EC2C1220B1C0d7D594F309AC7aD27B;
    address constant FACTORY_NEST = 0x7F055cE3c20ca04E3C1f2b6bb91b5937e888bfDA;
    DeployExitsV9 exits;
    DeployFeeRouterV3 router;

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"), 29_291_515); // pinned: pools move
        (exits, router) = (new DeployExitsV9(), new DeployFeeRouterV3());
    }

    function _list(address a, address b) internal pure returns (address[] memory f) {
        f = new address[](2);
        (f[0], f[1]) = (a, b);
    }

    function test_everyFactoryIsChecked() public {
        exits.checkFactories(_list(FACTORY_V8, FACTORY_NEST), OWNER);
        vm.expectRevert("factory: no code");
        exits.checkFactories(_list(FACTORY_V8, makeAddr("nothing")), OWNER);
        vm.expectRevert("factory: listed twice");
        exits.checkFactories(_list(FACTORY_V8, FACTORY_V8), OWNER);
        vm.expectRevert("factory: unexpected owner");
        exits.checkFactories(_list(FACTORY_V8, FACTORY_NEST), address(this));
        vm.expectRevert(); // a contract that is no factory
        exits.checkFactories(_list(FACTORY_V8, address(exits)), OWNER);
    }

    function test_secondKeyHasNoOtherRole() public {
        address[] memory f = _list(FACTORY_V8, FACTORY_NEST);
        exits.checkConfirmer(f, makeAddr("confirmer"));
        vm.expectRevert("confirmer: missing");
        exits.checkConfirmer(f, address(0));
        vm.expectRevert("confirmer: also a keeper");
        exits.checkConfirmer(f, 0x113c2f6c8d14f64AE298b62F65BBb475018CA004);
        vm.expectRevert("confirmer: also an owner");
        exits.checkConfirmer(f, OWNER);
        vm.expectRevert("confirmer: a contract, not a key");
        exits.checkConfirmer(f, FACTORY_V8);
    }

    function test_outsidePricesAreParsed() public {
        assertEq(router.parse("64.1"), 64.1e18);
        assertEq(router.parse("0.000012"), 0.000012e18);
        assertEq(router.parse("7"), 7e18);
        vm.expectRevert("price: missing");
        router.parse("");
        vm.expectRevert("price: digits and one point only");
        router.parse("1,5");
    }

    /// prices as they were at the pinned block, with HYPE at $64
    function test_deploymentStopsWhenAPoolIsOff() public {
        string[7] memory p = ["0.1962437131", "0.0001936716", "0.0136038105", "0.0005581315", "0.0007510808", "383.2401509458", "725.6104207191"];
        router.checkPrices("64", p);
        p[3] = "1";
        vm.expectRevert("a pool price does not match the price from outside");
        router.checkPrices("64", p);
    }

    function test_priceComesWithItsPlace() public {
        (string memory p, bool same) = router.source("USD_ICE", "0.0001936@Pool");
        assertEq(p, "0.0001936");
        assertTrue(same);
        (, same) = router.source("USD_KNTQ", "0.1962@hyperliquid");
        assertFalse(same);
        vm.expectRevert("USD_KNTQ: write price@place");
        router.source("USD_KNTQ", "0.1962");
    }

    function test_poolWithoutAnotherMarketIsComparedWithItsPast() public {
        bool[7] memory which;
        which[1] = true;
        router.checkRecent(which);
        assertEq(router.apart(1.1e18, 1e18), 2_100);
        assertEq(router.middle([uint160(5), 1, 4, 2, 3]), 3);
    }

    /// what the deployed router stored is checked again
    function test_storedReferencesAreChecked() public {
        string[7] memory p = ["0.1962437131", "0.0001936716", "0.0136038105", "0.0005581315", "0.0007510808", "383.2401509458", "725.6104207191"];
        router.setPrices("64", p);
        bool[7] memory none;
        PactolusFeeRouterV3 f = new PactolusFeeRouterV3(
            IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1), IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE),
            0xcFBAC9C54005E0A9d548FD5a5F4bBB717c9FAC40, 0xbA876237B0F021A6c6D852d6c26E107997cC5E81, 0, OWNER, 3 days, router.bounded(none)
        );
        router.checkStored(f);
        p[2] = "0.0142";
        router.setPrices("64", p);
        vm.expectRevert("a stored reference does not match the price from outside");
        router.checkStored(f);
        p[2] = "0.0136038105";
        router.setPrices("64", p);
        vm.prank(OWNER);
        f.removeRoute(0x49c08C6Bb912f512A467a2973FB93Cb2c91436dE);
        vm.expectRevert("stored: other number of routes");
        router.checkStored(f);
    }

    function _deploy(PactolusFeeRouterV3.RouteInit[] memory r) internal returns (PactolusFeeRouterV3) {
        return new PactolusFeeRouterV3(
            IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1), IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE),
            0xcFBAC9C54005E0A9d548FD5a5F4bBB717c9FAC40, 0xbA876237B0F021A6c6D852d6c26E107997cC5E81, 0, OWNER, 3 days, r
        );
    }

    /// every maxSwap is at most a tenth of what moves its pool by 1%; a thinner pool stops the script
    function test_sizesFitThePools() public {
        vm.createSelectFork(vm.rpcUrl("elysium"), 33_193_866);
        router = new DeployFeeRouterV3();
        router.checkDepth();
        PactolusFeeRouterV3.RouteInit[] memory r = router.routes();
        assertApproxEqRel(router.depth(r[0].key, r[0].tokenIn), 15_747e18, 1e15);
        assertApproxEqRel(router.depth(r[1].key, r[1].tokenIn), 2_223e18, 1e15);
        assertApproxEqRel(router.depth(r[3].key, r[3].tokenIn), 464_860e18, 1e15);
        vm.createSelectFork(vm.rpcUrl("elysium"), 30_011_877);
        router = new DeployFeeRouterV3();
        vm.expectRevert("a maxSwap is more than a tenth of its pool's 1% depth"); // MONTRA had 73 then
        router.checkDepth();
    }

    function test_routesLeaveRoomForAProtocolFee() public {
        PactolusFeeRouterV3.RouteInit[] memory r = new DeployFeeRouterV3().routes();
        for (uint256 i; i < r.length; i++) if (r[i].key.fee != 0x800000) assertGe(r[i].maxFee, r[i].key.fee + 1_000);
    }

    /// every first route gets a range around its price from outside, or around its own last half hour
    function test_firstRoutesAreBounded() public {
        string[7] memory p = ["0.1962437131", "0.0001936716", "0.0136038105", "0.0005581315", "0.0007510808", "383.2401509458", "725.6104207191"];
        router.setPrices("64", p);
        bool[7] memory which;
        (which[1], which[4]) = (true, true);
        router.checkRecent(which);
        PactolusFeeRouterV3.RouteInit[] memory r = router.bounded(which);
        for (uint256 i; i < 7; i++) {
            uint256 wide = router.apart(r[i].maxSqrtPriceX96, r[i].minSqrtPriceX96);
            uint256 bps = which[i] ? 5 * uint256(r[i].stepBps) : 300;
            assertApproxEqAbs(wide, (10_000 + bps) * 10_000 / (10_000 - bps) - 10_000, 2);
        }
        router.checkStored(_deploy(r));
        PactolusFeeRouterV3.RouteInit[] memory open = router.routes(); // without bounded() nothing is deployed
        vm.expectRevert(PactolusFeeRouterV3.PriceOutOfRange.selector);
        _deploy(open);
        p[5] = "400"; // 4% from its pool
        router.setPrices("64", p);
        r = router.bounded(which);
        vm.expectRevert(PactolusFeeRouterV3.PriceOutOfRange.selector);
        _deploy(r);
    }

    /// the range for applyRoute, from prices of other markets
    function test_rangeForTheOwner() public {
        string[7] memory p = ["0.1962437131", "0.0001936716", "0.0136038105", "0.0005581315", "0.0007510808", "383.2401509458", "725.6104207191"];
        router.setPrices("64", p);
        bool[7] memory none;
        PactolusFeeRouterV3.RouteInit[] memory r = router.bounded(none);
        PactolusFeeRouterV3 f = _deploy(r);
        vm.expectRevert("no proposed route for this token");
        router.range(address(f), r[5].tokenIn, "64", p[5]);
        vm.prank(OWNER);
        f.proposeRoute(r[5].tokenIn, r[5].key, 0.05e8, 3000, 50);
        (uint160 lo, uint160 hi) = router.range(address(f), r[5].tokenIn, "64", p[5]);
        assertEq(lo, r[5].minSqrtPriceX96);
        assertEq(hi, r[5].maxSqrtPriceX96);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        vm.prank(OWNER);
        f.applyRoute(r[5].tokenIn, lo, hi);
    }
}
