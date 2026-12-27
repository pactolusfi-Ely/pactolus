// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {LongBox} from "../src/LongBox.sol";
import {MockCore, MockLane, MockRead, MockRegistry} from "./Mocks.sol";

/// The two sales the bot may make, and the margin it may add. BTC here: asset 3, sizes with 5 decimals, 40x at most on the exchange.
contract LongBoxSellTest is Test {
    address constant ACCOUNT = address(0xACC0);
    address owner = makeAddr("owner");
    address bot = makeAddr("bot");
    MockLane lane = MockLane(address(0x3333));
    MockCore core = MockCore(address(0xE15));
    LongBox box;
    uint64 now_ = 1_800_000_000_000;

    // the pretend position
    int64 held;
    uint64 cost;
    int64 raw;
    uint32 lev = 2;
    uint256 mark; // whole dollars
    uint64 next; // number of the next sale
    bool refused;

    function setUp() public {
        vm.chainId(99801);
        vm.etch(address(lane), type(MockLane).runtimeCode);
        vm.etch(address(0x3335), type(MockRegistry).runtimeCode);
        vm.etch(address(core), type(MockCore).runtimeCode);
        address[4] memory reads = [address(0x806), address(0x807), address(0x813), address(0x803)];
        for (uint256 i; i < 4; i++) {
            vm.etch(reads[i], type(MockRead).runtimeCode);
        }
        core.set(now_, false);
        box = new LongBox(owner, ACCOUNT, bot, 3, 5, 40, 1000e6);
        price(50_000);
        show();
        vm.prank(owner);
        box.setLeverage(2);
        free(0);
    }

    function price(uint256 dollars) internal {
        mark = dollars;
        MockRead(address(0x806)).set(abi.encode(uint32(3)), abi.encode(dollars * 10));
        MockRead(address(0x807)).set(abi.encode(uint32(3)), abi.encode(dollars * 10));
    }

    function show() internal {
        MockRead(address(0x813)).set(abi.encode(ACCOUNT, uint32(3)), abi.encode(held, cost, raw, lev, true));
    }

    function free(uint64 dollars) internal {
        MockRead(address(0x803)).set(abi.encode(ACCOUNT), abi.encode(dollars));
    }

    /// 0.002 BTC at 50,000 with 2x: $100 bought with $50
    function open() internal {
        (held, cost, raw) = (200, 100e6, -50e6);
        show();
    }

    function later() internal {
        now_ += 40_000;
        core.set(now_, false);
    }

    /// What the exchange does with a sale at the mark: cost and margin go down in proportion, seen on the testnet on 2026-12-27.
    function fill(uint256 size8) internal {
        int64 n = int64(uint64(size8 / 1000));
        raw -= raw * n / held;
        cost -= uint64(uint256(cost) * uint64(n) / uint64(held));
        held -= n;
        show();
        later();
    }

    function sell(bool brake, uint64 size, uint64 limit) internal {
        vm.prank(bot);
        box.sell(next, brake, size, limit, now_ + 15_000);
        if (!refused) next++;
        refused = false;
    }

    function no(string memory why) internal {
        refused = true;
        vm.expectRevert(abi.encodeWithSelector(LongBox.Refused.selector, why));
    }

    function takeProfit(uint32 target, uint16 part) internal {
        vm.prank(owner);
        box.setTakeProfit(target, part);
    }

    function brake_(uint16 bps, uint256 dollars) internal {
        vm.prank(owner);
        box.setBrake(bps, dollars);
    }

    // ---- both ----

    function test_off_by_default_at_any_price() public {
        open();
        for (uint256 p = 26_000; p < 200_000; p += 17_000) {
            price(p);
            no("take profit is off");
            sell(false, 200_000, uint64(p * 1e8));
            no("the brake is off");
            sell(true, 200_000, uint64(p * 1e8));
            no("far enough from liquidation");
            vm.prank(bot);
            box.addMargin(1);
        }
    }

    function test_only_the_bot_sells_and_only_the_owner_sets() public {
        open();
        takeProfit(2000, 10_000);
        brake_(6700, 100e6);
        price(60_000);
        address[2] memory who = [owner, makeAddr("thief")];
        for (uint256 i; i < 2; i++) {
            vm.startPrank(who[i]);
            vm.expectRevert(LongBox.NotBot.selector);
            box.sell(0, false, 200_000, 60_000e8, now_ + 1);
            vm.expectRevert(LongBox.NotBot.selector);
            box.addMargin(1);
            vm.stopPrank();
        }
        vm.startPrank(bot);
        vm.expectRevert(LongBox.NotOwner.selector);
        box.setTakeProfit(1, 1);
        vm.expectRevert(LongBox.NotOwner.selector);
        box.setBrake(1, 1);
        vm.stopPrank();
        vm.prank(owner);
        box.pause();
        vm.expectRevert(LongBox.IsPaused.selector);
        sell(false, 200_000, 60_000e8);
        vm.expectRevert(LongBox.IsPaused.selector);
        vm.prank(bot);
        box.addMargin(1);
    }

    function test_settings_that_make_no_sense() public {
        uint32[4] memory t = [uint32(0), 5, 5, 1_000_001];
        uint16[4] memory p = [uint16(5), 0, 10_001, 5];
        for (uint256 i; i < 4; i++) {
            no("target and part");
            takeProfit(t[i], p[i]);
        }
        no("at most 90%");
        brake_(9001, 0);
        refused = false;
        no("the exchange's maximum leverage");
        new LongBox(owner, ACCOUNT, bot, 3, 5, 2, 0);
    }

    function test_a_sale_goes_out_reduce_only_once_per_number_and_one_at_a_time() public {
        open();
        takeProfit(2000, 5000);
        price(55_100);
        sell(false, 100_000, 55_000e8 + 1e8);
        assertEq(
            lane.last(),
            abi.encodePacked(
                hex"01010104",
                abi.encode(1, now_ + 15_000, 3, false, uint64(55_001e8), 100_000, true, 3),
                abi.encode(box.sellCloid(0))
            )
        );
        no("the last order is still on its way");
        sell(false, 100_000, 55_001e8);
        later();
        no("not the next sale");
        vm.prank(bot);
        box.sell(0, false, 100_000, 55_001e8, now_ + 1);
        refused = false;
        no("deadline");
        vm.prank(bot);
        box.sell(1, false, 100_000, 55_001e8, now_ + 30_001);
        assertTrue(box.sellCloid(0) != box.buyCloid(0) && box.sellCloid(0) != box.closeCloid(0));
    }

    function test_sane_prices_and_fresh_data_for_sales_too() public {
        open();
        takeProfit(2000, 10_000);
        price(60_000);
        MockRead(address(0x807)).set(abi.encode(uint32(3)), abi.encode(uint64(580_000)));
        no("mark and oracle too far apart");
        sell(false, 200_000, 60_000e8);
        price(60_000);
        core.set(now_, true);
        vm.expectRevert(MockCore.NotLive.selector);
        sell(false, 200_000, 60_000e8);
    }

    // ---- take profit ----

    /// 20% on the margin at 2x is 10% on the price: 55,000
    function test_the_target_is_a_gain_on_the_margin() public {
        open();
        takeProfit(2000, 10_000);
        price(54_999);
        no("the target is not reached");
        sell(false, 200_000, 55_000e8);
        price(55_010);
        (uint64 size, uint64 limit) = box.sellable(false);
        assertEq(size, 200_000);
        assertEq(limit, 55_001e8);
        no("price too low");
        sell(false, 200_000, 55_000e8);
        no("size");
        sell(false, 201_000, 55_001e8);
        no("size"); // not a step of the exchange
        sell(false, 199_999, 55_001e8);
        sell(false, 200_000, 55_001e8);
        assertEq(lane.count(), 2);
    }

    /// Never at a loss, whatever the bot asks for and the owner has set.
    function testFuzz_take_profit_never_sells_under_the_target(uint32 target, uint16 part, uint32 p, uint64 size, uint64 limit) public {
        open();
        target = uint32(bound(target, 1, 20_000));
        part = uint16(bound(part, 1, 10_000));
        p = uint32(bound(p, 45_000, 110_000));
        takeProfit(target, part);
        price(p);
        size = uint64(bound(size, 1, 220)) * 1000;
        limit = uint64(bound(limit, uint256(p) * 98 / 100, uint256(p) * 102 / 100)) * 1e8;
        vm.prank(bot);
        try box.sell(0, false, size, limit, now_ + 1) {
            uint256 gain = target / 2 > 20 ? target / 2 : 20;
            assertGe(uint256(limit) * 10_000, 50_000e8 * (10_000 + gain));
            assertGe(uint256(limit) * 100, uint256(p) * 1e8 * 99);
            assertLe(uint256(size) * 10_000, uint256(200_000) * part);
        } catch {
            assertEq(lane.count(), 1); // the leverage of the start
        }
    }

    function test_the_smallest_target_still_pays_the_trading_fees() public {
        open();
        takeProfit(1, 10_000);
        price(50_099);
        no("the target is not reached");
        sell(false, 200_000, 50_200e8);
        price(50_110);
        (, uint64 limit) = box.sellable(false);
        assertEq(limit, 50_101e8);
    }

    function test_the_same_profit_is_not_taken_twice() public {
        open();
        takeProfit(2000, 5000);
        price(56_000);
        sell(false, 100_000, 55_440e8);
        fill(100_000);
        no("the target is not reached");
        box.sellable(false);
        refused = false;
        price(61_599);
        no("the target is not reached");
        box.sellable(false);
        refused = false;
        price(61_610); // 10% over the price of the last time
        (uint64 size,) = box.sellable(false);
        assertEq(size, 50_000);
    }

    function test_what_was_not_filled_may_be_tried_again_but_no_more() public {
        open();
        takeProfit(2000, 5000);
        price(56_000);
        sell(false, 100_000, 55_440e8);
        fill(30_000);
        price(55_500); // lower than the first time, still over the target
        (uint64 size,) = box.sellable(false);
        assertEq(size, 70_000);
        sell(false, 70_000, 55_001e8);
        fill(60_000);
        no("the target is not reached"); // $5 are left of it: too little for an order, so it counts as done
        box.sellable(false);
        refused = false;
    }

    function test_a_buy_ends_the_step() public {
        open();
        takeProfit(2000, 5000);
        price(56_000);
        sell(false, 100_000, 55_440e8);
        later(); // nothing was filled
        vm.prank(bot);
        box.buy(0, 20_000, 56_000e8, now_ + 1);
        (,, uint64 at) = box.taking();
        assertEq(at, 0);
        later();
        sell(false, 100_000, 55_440e8);
        fill(50_000);
        vm.prank(bot);
        box.buy(1, 20_000, 56_000e8, now_ + 1);
        later();
        (held, cost) = (170, 86e6);
        show();
        no("the target is not reached"); // 50% of the first sale is not made up for with new coins
        box.sellable(false);
        refused = false;
        (held, cost, raw) = (0, 0, 0);
        show();
        vm.prank(bot);
        box.buy(2, 20_000, 56_000e8, now_ + 1);
        (,, at) = box.taking();
        assertEq(at, 0);
    }

    function test_the_minimum_does_not_count_for_the_end_of_a_long() public {
        (held, cost, raw) = (10, 5e6, -25e5);
        show();
        takeProfit(2000, 5000);
        price(56_000);
        no("under $10");
        sell(false, 5_000, 55_440e8);
        takeProfit(2000, 10_000);
        sell(false, 10_000, 55_440e8);
    }

    function test_no_long_nothing_to_sell() public {
        takeProfit(2000, 10_000);
        brake_(6700, 1e6);
        for (uint256 i; i < 2; i++) {
            no("no long is open");
            sell(i == 1, 1000, 50_000e8);
            held = -5;
            show();
        }
    }

    // ---- the safety brake ----

    /// 2x of BTC: a fresh long is liquidated 49.4% lower. 67% of that: 33.1%. Reached at about 37,860.
    function test_the_brake_acts_only_in_danger() public {
        open();
        brake_(6700, 100e6);
        price(37_900);
        no("far enough from liquidation");
        sell(true, 10_000, 37_900e8);
        price(37_800);
        (uint64 size, uint64 limit) = box.sellable(true);
        // equity 75.6 - 50 = 25.6, twice that is 51.2: 0.00135 BTC stay
        assertEq(size, 65_000);
        assertEq(limit, 37_422e8);
        no("price too low");
        sell(true, size, limit - 1e8);
        no("size");
        sell(true, size + 1000, limit);
        sell(true, size, limit); // at a loss, that is what it is for
    }

    function test_sale_then_margin_and_the_long_is_fresh_again() public {
        open();
        brake_(6700, 100e6);
        price(37_800);
        (uint64 size, uint64 limit) = box.sellable(true);
        sell(true, size, limit);
        fill(size);
        no("sold already, margin has to be added"); // the distance is the same as before, and yet nothing more may go
        box.sellable(true);
        refused = false;
        uint256 missing = box.missingMargin();
        assertApproxEqAbs(missing, 82e5, 2e5); // about what the sale freed: 32.5% of 25.6
        free(uint64(missing) - 1);
        no("not that much is free");
        vm.prank(bot);
        box.addMargin(uint64(missing));
        refused = false;
        free(50e6);
        no("more margin than is missing");
        vm.prank(bot);
        box.addMargin(uint64(missing) + 1);
        refused = false;
        vm.prank(bot);
        box.addMargin(uint64(missing));
        assertEq(lane.last(), abi.encodePacked(hex"01010002", abi.encode(3, true, true, uint64(missing))));
        assertEq(box.marginAllowance(), 100e6 - missing);
        no("the last order is still on its way");
        vm.prank(bot);
        box.addMargin(1);
        refused = false;
        raw += int64(uint64(missing));
        show();
        later();
        no("far enough from liquidation");
        box.sellable(true);
        refused = false;
        price(25_000);
        (size,) = box.sellable(true); // the next danger is a new one
        assertGt(size, 0);
    }

    function test_margin_only_within_the_owners_dollars() public {
        open();
        brake_(6700, 3e6);
        price(37_000);
        free(50e6);
        no("over the margin allowance");
        vm.prank(bot);
        box.addMargin(3e6 + 1);
        refused = false;
        vm.prank(bot);
        box.addMargin(3e6);
        later();
        no("over the margin allowance");
        vm.prank(bot);
        box.addMargin(1);
        refused = false;
    }

    function test_without_margin_it_sells_again_only_after_another_fall() public {
        open();
        brake_(6700, 0);
        price(37_800);
        sell(true, 65_000, 37_422e8);
        fill(65_000);
        price(36_000);
        no("sold already, margin has to be added");
        box.sellable(true);
        refused = false;
        price(35_900);
        (uint64 size,) = box.sellable(true);
        assertGt(size, 0);
    }

    function test_a_small_long_sells_what_an_order_needs_or_all_of_it() public {
        (held, cost, raw) = (50, 25e6, -125e5);
        show();
        brake_(6700, 0);
        price(37_800);
        (uint64 size, uint64 limit) = box.sellable(true);
        assertGe(uint256(size) * limit, 10e16);
        assertLe(size, 29_000);
        (held, cost, raw) = (20, 10e6, -5e6);
        show();
        (size, limit) = box.sellable(true);
        assertEq(size, 20_000);
        sell(true, size, limit);
    }

    function test_no_buy_in_danger_and_no_brake_at_1x() public {
        open();
        brake_(6700, 0);
        price(37_800);
        no("too close to liquidation");
        vm.prank(bot);
        box.buy(0, 30_000, 37_800e8, now_ + 1);
        refused = false;
        (held, cost, raw) = (0, 0, 0);
        show();
        vm.prank(owner);
        box.setLeverage(1);
        (held, cost, raw, lev) = (200, 100e6, -5e4, 1);
        show();
        price(1000);
        no("far enough from liquidation");
        box.sellable(true);
        refused = false;
    }

    /// Whatever happens, a brake sale leaves at least the size a fresh long would have, or what an order's minimum asks.
    function testFuzz_the_brake_never_sells_more_than_the_rule(uint32 p, uint16 bps, uint32 lev_, uint64 size, uint32 n) public {
        lev_ = uint32(bound(lev_, 2, 5));
        vm.prank(owner);
        box.setLeverage(lev_);
        lev = lev_;
        held = int64(uint64(bound(n, 10, 1000)));
        cost = uint64(held) * 5e5;
        raw = -int64(cost - cost / lev_);
        show();
        bps = uint16(bound(bps, 1, 9000));
        brake_(bps, 0);
        p = uint32(bound(p, 20_000, 55_000));
        price(p);
        size = uint64(bound(size, 1, uint64(held))) * 1000;
        uint64 limit = uint64((uint256(p) * 99 + 99) / 100) * 1e8;
        vm.prank(bot);
        try box.sell(0, true, size, limit, now_ + 1) {
            uint256 value = uint256(uint64(held)) * p * 10;
            uint256 borrowed = uint64(-raw);
            // with the exchange's own rule: liquidated at borrowed / size / (1 - 1.25%)
            uint256 used = borrowed * 1e18 / value * 10_000 / 9875;
            uint256 fresh = 1e18 - (1e18 * uint256(lev_ - 1) / lev_) * 10_000 / 9875;
            assertLe(used >= 1e18 ? 0 : (1e18 - used) * 10_000, fresh * bps + 1e8);
            uint256 left = value > borrowed ? value - borrowed : 0;
            uint256 rest = (uint256(uint64(held)) - size / 1000) * p * 10;
            assertTrue(rest + uint256(p) * 10 >= left * lev_ || uint256(size) * p <= 11e8 + uint256(p) * 2000);
        } catch {}
    }
}
