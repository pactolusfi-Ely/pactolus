// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/Test.sol";
import {AuditStakingTest, IPctls, IT} from "./AuditStaking.t.sol";
import {PactolusStaking} from "../../src/PactolusStaking.sol";
import {PactolusFeeRouter} from "../../src/PactolusFeeRouter.sol";
import {PoolKey} from "../../src/interfaces/IUniswapV4.sol";

/// Regressions for the staking / router audit: F1 (PCTLS holder HYPE), F2 (dust convert), W2/W3 (thin routes).
contract AuditStakingFixedTest is AuditStakingTest {
    address constant KNTQ_ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;

    function setUp() public override {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        staking = new PactolusStaking(PCTLS, USDC);
        // the fixed DeployV7 routes (ICE / MONTRA maxSwap cut to ~$25)
        PactolusFeeRouter.RouteInit[] memory r = new PactolusFeeRouter.RouteInit[](4);
        r[0] = PactolusFeeRouter.RouteInit(KNTQ_, PoolKey(address(0), KNTQ_, 3000, 60, address(0)), 1_500e18);
        r[1] = PactolusFeeRouter.RouteInit(ICE, PoolKey(ICE, USDC, 10_000, 100, address(0)), 110_000e18);
        r[2] = PactolusFeeRouter.RouteInit(MONTRA, PoolKey(MONTRA, USDC, 20_000, 200, address(0)), 2_000e18);
        r[3] = PactolusFeeRouter.RouteInit(HERMES, PoolKey(HERMES, USDC, 40_000, 400, address(0)), 750_000e18);
        router = new PactolusFeeRouter(PM, SV, address(staking), 0, r);
    }

    /// F1: the HYPE that staked PCTLS earns as a PCTLS holder reaches the stakers
    function test_fix_F1_pctlsHolderRewardsHarvested() public {
        _givePctls(address(0xA11CE), 10_000_000e18);
        vm.prank(address(0xA11CE));
        staking.stake(10_000_000e18);
        vm.deal(address(this), 100 ether);
        (bool ok,) = PCTLS.call{value: 100 ether}("");
        assertTrue(ok);
        IPctls(PCTLS).distribute();
        _fwd(2 hours);
        uint256 e = IPctls(PCTLS).earned(address(staking));
        assertGt(e, 0);
        staking.harvest();
        assertApproxEqRel(address(staking).balance, e, 0.01e18, "HYPE arrived");
        assertEq(staking.nativeBooked(), address(staking).balance, "booked");
        _fwd(7 days);
        uint256 got = staking.earned(address(0xA11CE), address(0));
        assertApproxEqRel(got, address(staking).balance, 1e12, "streamed to the staker");
        vm.prank(address(0xA11CE));
        staking.claim();
        assertEq(staking.nativeBooked(), address(staking).balance);
    }

    /// F2: convert always sells the full slot, so dust calls can't hold the route
    function test_fix_F2_convertAlwaysFullSlot() public {
        deal(KNTQ_, address(router), 100_000e18);
        for (uint256 i; i < 3; i++) { _fwd(31 minutes); router.poke(KNTQ_); }
        (uint256 used,) = router.convert(KNTQ_, 1e6, 0);
        assertGt(used, 1_000e18, "dust request still sells a full slot");
    }

    /// W2 / W3 with the smaller routes: the reference walk + sandwich no longer pays
    function test_fix_W2_iceWalkUnprofitable() public {
        PoolKey memory k = PoolKey(ICE, USDC, 10_000, 100, address(0));
        (, int24 tick,,) = SV.getSlot0(keccak256(abi.encode(k)));
        int24 hi = (tick / 100) * 100 + 100;
        (int256 pnl, int256 loss) = _walk(ICE, k, 30, 48, 10, hi - 3_000, hi);
        console2.log("ICE attacker PnL / router loss (USDC wei)"); console2.logInt(pnl); console2.logInt(loss);
        assertLt(pnl, 0);
    }

    function test_fix_W3_montraWalkUnprofitable() public {
        PoolKey memory k = PoolKey(MONTRA, USDC, 20_000, 200, address(0));
        (, int24 tick,,) = SV.getSlot0(keccak256(abi.encode(k)));
        int24 hi = (tick / 200) * 200 + 200;
        (int256 pnl, int256 loss) = _walk(MONTRA, k, 30, 48, 10, hi - 3_000, hi);
        console2.log("MONTRA attacker PnL / router loss (USDC wei)"); console2.logInt(pnl); console2.logInt(loss);
        assertLt(pnl, 0);
    }
}
