// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {ShortBox} from "../src/ShortBox.sol";
import {MockCore, MockLane, MockRead, MockRegistry} from "./Mocks.sol";

/// The rules of a short: take profit, safety brake, margin, the average, waiting for a rise, the trend. BTC: asset 3, 5 decimals, 40x at most.
contract ShortBoxRulesTest is Test {
    address constant ACCOUNT = address(0xACC0);
    address owner = makeAddr("owner");
    address bot = makeAddr("bot");
    MockLane lane = MockLane(address(0x3333));
    MockCore core = MockCore(address(0xE15));
    ShortBox box;
    uint64 constant HOUR = 3_600_000;
    uint64 now_ = 1_800_000_000_000;

    int64 held; // below zero
    uint64 cost;
    int64 raw;
    uint32 lev = 2;
    bool isolated = true;
    uint256 mark;
    uint64 next; // number of the next purchase
    uint64 nextOpen;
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
        time(0);
        box = new ShortBox(owner, ACCOUNT, bot, 3, 5, 40, 10_000e6);
        price(50_000);
        show();
        leverage(2);
        free(100e6);
    }

    function time(uint64 more) internal {
        now_ += more;
        core.set(now_, false);
        vm.warp(now_ / 1000);
    }

    function prices(uint256 m, uint256 oracle) internal {
        mark = m;
        MockRead(address(0x806)).set(abi.encode(uint32(3)), abi.encode(m * 10));
        MockRead(address(0x807)).set(abi.encode(uint32(3)), abi.encode(oracle * 10));
    }

    function price(uint256 dollars) internal {
        prices(dollars, dollars);
    }

    function show() internal {
        MockRead(address(0x813)).set(abi.encode(ACCOUNT, uint32(3)), abi.encode(held, cost, raw, lev, isolated));
    }

    function free(uint64 dollars) internal {
        MockRead(address(0x803)).set(abi.encode(ACCOUNT), abi.encode(dollars));
    }

    function leverage(uint32 l) internal {
        vm.prank(owner);
        box.setLeverage(l);
        lev = l;
        show();
    }

    /// 0.002 BTC at 50,000 with 2x: sold for $100, with $50 of margin
    function open() internal {
        (held, cost, raw) = (-200, 100e6, 150e6);
        show();
    }

    /// What the exchange does with a purchase at the mark: both go down in proportion.
    function fill(uint256 size8) internal {
        int64 n = int64(uint64(size8 / 1000));
        raw += raw * n / held;
        cost -= uint64(uint256(cost) * uint64(n) / uint64(-held));
        held += n;
        show();
        time(40_000);
    }

    function cover(bool brake, uint64 size, uint64 limit) internal {
        vm.prank(bot);
        box.sell(next, brake, size, limit, now_ + 15_000);
        if (!refused) next++;
        refused = false;
    }

    function coverTrend(uint64 size, uint64 limit) internal {
        vm.prank(bot);
        box.sellTrend(next, size, limit, now_ + 15_000);
        if (!refused) next++;
        refused = false;
    }

    /// an order worth about `dollars` at the price `p`, both whole dollars
    function add(bool high, uint256 dollars, uint256 p) internal {
        uint64 size = uint64(dollars * 1e8 / p / 1000 * 1000);
        vm.prank(bot);
        if (high) box.buyDip(nextOpen, size, uint64(p * 1e8), now_ + 15_000);
        else box.buy(nextOpen, size, uint64(p * 1e8), now_ + 15_000);
        if (!refused) nextOpen++;
        refused = false;
    }

    function no(string memory why) internal {
        refused = true;
        vm.expectRevert(abi.encodeWithSelector(ShortBox.Refused.selector, why));
    }

    function noQuote(bool brake, string memory why) internal {
        vm.expectRevert(abi.encodeWithSelector(ShortBox.Refused.selector, why));
        box.sellable(brake);
    }

    function takeProfit(uint32 target, uint16 part) internal {
        vm.prank(owner);
        box.setTakeProfit(target, part);
    }

    function brake_(uint16 bps, uint256 dollars) internal {
        vm.prank(owner);
        box.setBrake(bps, dollars);
    }

    function average(uint32 hours_) internal {
        vm.prank(owner);
        box.setAverage(hours_);
    }

    function rise(uint16 above, uint16 hold) internal {
        vm.prank(owner);
        box.setDip(above, hold);
    }

    function trend(uint16 band, uint32 rest) internal {
        vm.prank(owner);
        box.setTrend(band, rest);
    }

    function watch(uint256 n, uint64 every) internal {
        for (uint256 i; i < n; i++) {
            time(every);
            box.observe();
        }
    }

    // ---- both ----

    function test_off_by_default_at_any_price() public {
        open();
        for (uint256 p = 5_000; p < 100_000; p += 9_000) {
            price(p);
            no("take profit is off");
            cover(false, 200_000, uint64(p * 1e8));
            no("the brake is off");
            cover(true, 200_000, uint64(p * 1e8));
            no("the trend rule is off");
            coverTrend(200_000, uint64(p * 1e8));
            no("far enough from liquidation");
            vm.prank(bot);
            box.addMargin(1);
            refused = false;
        }
    }

    function test_only_the_bot_acts_only_the_owner_sets_and_a_pause_stops_all() public {
        open();
        address[2] memory who = [owner, makeAddr("thief")];
        for (uint256 i; i < 2; i++) {
            vm.startPrank(who[i]);
            vm.expectRevert(ShortBox.NotBot.selector);
            box.sell(0, false, 200_000, 40_000e8, now_ + 1);
            vm.expectRevert(ShortBox.NotBot.selector);
            box.sellTrend(0, 200_000, 40_000e8, now_ + 1);
            vm.expectRevert(ShortBox.NotBot.selector);
            box.buyDip(0, 200_000, 40_000e8, now_ + 1);
            vm.expectRevert(ShortBox.NotBot.selector);
            box.addMargin(1);
            vm.stopPrank();
        }
        vm.startPrank(bot);
        vm.expectRevert(ShortBox.NotOwner.selector);
        box.setTakeProfit(1, 1);
        vm.expectRevert(ShortBox.NotOwner.selector);
        box.setBrake(1, 1);
        vm.expectRevert(ShortBox.NotOwner.selector);
        box.setAverage(1);
        vm.expectRevert(ShortBox.NotOwner.selector);
        box.setDip(1, 1);
        vm.expectRevert(ShortBox.NotOwner.selector);
        box.setTrend(100, 1);
        vm.stopPrank();
        vm.prank(owner);
        box.pause();
        vm.startPrank(bot);
        vm.expectRevert(ShortBox.IsPaused.selector);
        box.sell(0, true, 200_000, 40_000e8, now_ + 1);
        vm.expectRevert(ShortBox.IsPaused.selector);
        box.sellTrend(0, 200_000, 40_000e8, now_ + 1);
        vm.expectRevert(ShortBox.IsPaused.selector);
        box.addMargin(1);
        vm.stopPrank();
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
        no("at most 2400 hours");
        average(2401);
        no("a rule needs the average");
        rise(1000, 5000);
        no("a rule needs the average");
        trend(200, 24);
        refused = false;
        average(24);
        no("price and part");
        rise(5001, 1);
        no("price and part");
        rise(1, 0);
        no("band and rest");
        trend(99, 1);
        no("band and rest");
        trend(100, 0);
        rise(1000, 5000);
        no("dip and trend want the opposite");
        trend(200, 24);
        no("a rule needs the average");
        average(0);
        rise(0, 0);
        trend(200, 24);
        no("dip and trend want the opposite");
        rise(1000, 5000);
    }

    /// A price can fall by all of itself and not more, so at 2x the gain on the margin stays under 200%.
    function test_a_target_nobody_can_reach_is_refused_also_through_the_leverage() public {
        no("a price cannot fall that far");
        takeProfit(20_000, 10_000);
        takeProfit(19_999, 10_000);
        no("a price cannot fall that far");
        vm.prank(owner);
        box.setLeverage(1);
        refused = false;
        leverage(5); // 19999 is 40% there
        assertEq(box.leverage(), 5);
    }

    function test_a_purchase_goes_out_reduce_only_once_per_number_and_one_at_a_time() public {
        open();
        takeProfit(2000, 5000);
        price(44_900);
        cover(false, 100_000, 44_999e8);
        assertEq(
            lane.last(),
            abi.encodePacked(
                hex"01010104",
                abi.encode(1, now_ + 15_000, 3, true, uint64(44_999e8), 100_000, true, 3),
                abi.encode(box.sellCloid(0))
            )
        );
        no("the last order is still on its way");
        cover(false, 100_000, 44_999e8);
        time(40_000);
        no("not the next purchase");
        vm.prank(bot);
        box.sell(0, false, 100_000, 44_999e8, now_ + 1);
        no("deadline");
        vm.prank(bot);
        box.sell(1, false, 100_000, 44_999e8, now_ + 30_001);
        assertTrue(box.sellCloid(0) != box.buyCloid(0) && box.sellCloid(0) != box.closeCloid(0));
    }

    function test_sane_prices_and_fresh_data_for_purchases_too() public {
        open();
        takeProfit(2000, 10_000);
        prices(40_000, 41_000);
        no("mark and oracle too far apart");
        cover(false, 200_000, 40_000e8);
        price(40_000);
        core.set(now_, true);
        vm.expectRevert(MockCore.NotLive.selector);
        cover(false, 200_000, 40_000e8);
    }

    // ---- take profit ----

    /// 20% on the margin at 2x is 10% on the price: 45,000
    function test_the_target_is_a_gain_on_the_margin() public {
        open();
        takeProfit(2000, 10_000);
        price(45_001);
        no("the target is not reached");
        cover(false, 200_000, 45_000e8);
        price(44_990);
        (uint64 size, uint64 limit) = box.sellable(false);
        assertEq(size, 200_000);
        assertEq(limit, 45_000e8);
        no("price too high");
        cover(false, 200_000, 45_001e8);
        no("size");
        cover(false, 201_000, 45_000e8);
        no("size");
        cover(false, 199_999, 45_000e8);
        cover(false, 200_000, 45_000e8);
        assertEq(lane.count(), 2);
        price(40_000);
        (, limit) = box.sellable(false);
        assertEq(limit, 40_400e8); // and never more than 1% over the mark
    }

    /// Never at a loss, whatever the bot asks for and the owner has set.
    function testFuzz_take_profit_never_buys_back_over_the_target(uint32 target, uint16 part, uint32 p, uint64 size, uint64 limit) public {
        open();
        target = uint32(bound(target, 1, 19_000));
        part = uint16(bound(part, 1, 10_000));
        p = uint32(bound(p, 5_000, 55_000));
        takeProfit(target, part);
        price(p);
        size = uint64(bound(size, 1, 220)) * 1000;
        limit = uint64(bound(limit, uint256(p) * 98 / 100, uint256(p) * 102 / 100)) * 1e8;
        vm.prank(bot);
        try box.sell(0, false, size, limit, now_ + 1) {
            uint256 gain = target / 2 > 20 ? target / 2 : 20;
            assertLe(uint256(limit) * 10_000, 50_000e8 * (10_000 - gain));
            assertLe(uint256(limit) * 100, uint256(p) * 1e8 * 101);
            assertLe(uint256(size) * 10_000, uint256(200_000) * part);
        } catch {
            assertEq(lane.count(), 1); // the leverage of the start
        }
    }

    function test_the_smallest_target_still_pays_the_trading_fees() public {
        open();
        takeProfit(1, 10_000);
        price(49_901);
        no("the target is not reached");
        cover(false, 200_000, 49_900e8);
        price(49_890);
        (, uint64 limit) = box.sellable(false);
        assertEq(limit, 49_900e8);
    }

    function test_the_same_profit_is_not_taken_twice() public {
        open();
        takeProfit(2000, 5000);
        price(44_000);
        cover(false, 100_000, 44_440e8);
        fill(100_000);
        noQuote(false, "the target is not reached");
        price(39_601);
        noQuote(false, "the target is not reached");
        price(39_600); // 10% under the price of the last time
        (uint64 size,) = box.sellable(false);
        assertEq(size, 50_000);
    }

    function test_what_was_not_filled_may_be_tried_again_but_no_more() public {
        open();
        takeProfit(2000, 5000);
        price(44_000);
        cover(false, 100_000, 44_440e8);
        fill(30_000);
        price(44_500); // higher than the first time, still under the target
        (uint64 size,) = box.sellable(false);
        assertEq(size, 70_000);
        cover(false, 70_000, 44_900e8);
        fill(60_000);
        noQuote(false, "the target is not reached"); // $5 are left of it: too little for an order, so it counts as done
    }

    function test_a_new_order_ends_the_step() public {
        open();
        takeProfit(2000, 5000);
        price(44_000);
        cover(false, 100_000, 44_440e8);
        time(40_000); // nothing was filled
        add(false, 11, 44_000);
        (,, uint64 at) = box.taking();
        assertEq(at, 0);
        time(40_000);
        cover(false, 100_000, 44_440e8);
        fill(50_000);
        add(false, 11, 44_000);
        time(40_000);
        (held, cost) = (-170, 83e6);
        show();
        noQuote(false, "the target is not reached"); // 50% of the first step is not made up for with new coins
        (held, cost, raw) = (0, 0, 0);
        show();
        add(false, 11, 44_000);
        (,, at) = box.taking();
        assertEq(at, 0);
    }

    function test_the_minimum_does_not_count_for_the_end_of_a_short() public {
        (held, cost, raw) = (-10, 5e6, 75e5);
        show();
        takeProfit(2000, 5000);
        price(44_000);
        no("under $10");
        cover(false, 5_000, 44_440e8);
        takeProfit(2000, 10_000);
        cover(false, 10_000, 44_440e8);
    }

    function test_no_short_nothing_to_buy_back() public {
        takeProfit(2000, 10_000);
        brake_(6700, 1e6);
        for (uint256 i; i < 3; i++) {
            no("no short is open");
            cover(i % 2 == 1, 1000, 50_000e8);
            held = 5;
            show();
        }
    }

    // ---- the safety brake ----

    /// 2x of BTC: a fresh short is liquidated 48.1% higher. 67% of that: 32.3%. 150 / 0.002 / 1.0125 = 74,074, so at about 56,000.
    function test_the_brake_acts_only_in_danger() public {
        open();
        brake_(6700, 100e6);
        price(55_900);
        no("far enough from liquidation");
        cover(true, 10_000, 55_900e8);
        price(56_100);
        (uint64 size, uint64 limit) = box.sellable(true);
        // equity 150 - 112.2 = 37.8, twice that is 75.6: 0.00134 BTC stay
        assertEq(size, 66_000);
        assertEq(limit, 56_661e8);
        no("price too high");
        cover(true, size, limit + 1e8);
        no("size");
        cover(true, size + 1000, limit);
        cover(true, size, limit); // at a loss, that is what it is for
    }

    function test_purchase_then_margin_and_the_short_is_fresh_again() public {
        open();
        brake_(6700, 100e6);
        price(56_100);
        (uint64 size, uint64 limit) = box.sellable(true);
        cover(true, size, limit);
        fill(size);
        noQuote(true, "bought back already, margin has to be added"); // the distance is the same as before, and yet nothing more may go
        uint256 missing = box.missingMargin();
        assertApproxEqAbs(missing, 1225e4, 2e5); // about what the purchase freed: 33% of 37.8
        free(uint64(missing) - 1);
        no("not that much is free");
        vm.prank(bot);
        box.addMargin(uint64(missing));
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
        time(40_000);
        noQuote(true, "far enough from liquidation");
        price(75_000);
        (size,) = box.sellable(true); // the next danger is a new one
        assertGt(size, 0);
    }

    function test_margin_only_within_the_owners_dollars() public {
        open();
        brake_(6700, 3e6);
        price(57_000);
        no("over the margin allowance");
        vm.prank(bot);
        box.addMargin(3e6 + 1);
        refused = false;
        vm.prank(bot);
        box.addMargin(3e6);
        time(40_000);
        no("over the margin allowance");
        vm.prank(bot);
        box.addMargin(1);
        refused = false;
    }

    function test_without_margin_it_buys_back_again_only_after_another_rise() public {
        open();
        brake_(6700, 0);
        price(56_100);
        cover(true, 66_000, 56_661e8);
        fill(66_000);
        price(58_904);
        noQuote(true, "bought back already, margin has to be added");
        price(58_905);
        (uint64 size,) = box.sellable(true);
        assertGt(size, 0);
    }

    function test_a_small_short_buys_back_what_an_order_needs_or_all_of_it() public {
        (held, cost, raw) = (-50, 25e6, 375e5);
        show();
        brake_(6700, 0);
        price(56_100);
        (uint64 size, uint64 limit) = box.sellable(true);
        assertGe(uint256(size) * 56_100e8, 10e16);
        assertLe(size, 20_000);
        (held, cost, raw) = (-19, 95e5, 1425e4);
        show();
        (size, limit) = box.sellable(true);
        assertEq(size, 19_000);
        cover(true, size, limit);
    }

    /// The other difference to a long: nothing is borrowed at 1x, and yet a price that nearly doubles liquidates it.
    function test_the_brake_works_at_1x_too() public {
        leverage(1);
        (held, cost, raw) = (-200, 100e6, 200e6);
        show();
        brake_(5000, 0);
        // liquidated at 200 / 0.002 / 1.0125 = 98,765, fresh distance 97.5%, half of it: at 66,384
        price(66_300);
        noQuote(true, "far enough from liquidation");
        price(66_500);
        (uint64 size,) = box.sellable(true);
        assertGt(size, 0);
        no("too close to liquidation");
        add(false, 20, 66_500);
    }

    function test_past_the_end_all_of_it_goes_and_a_cross_short_is_left_alone() public {
        open();
        brake_(6700, 0);
        price(76_000); // more than there is
        (uint64 size,) = box.sellable(true);
        assertEq(size, 200_000);
        raw = 0;
        show();
        (size,) = box.sellable(true);
        assertEq(size, 200_000);
        isolated = false; // then HyperCore shows no margin of its own for it: seen on the testnet
        show();
        noQuote(true, "far enough from liquidation");
    }

    /// Against the exchange's own rule, worked out another way: liquidated when what is left is under half of 1/40 of the worth.
    function testFuzz_the_brake_never_buys_back_more_than_the_rule(uint32 p, uint16 bps, uint32 lev_, uint64 size, uint32 n) public {
        leverage(uint32(bound(lev_, 1, 5)));
        held = -int64(uint64(bound(n, 10, 1000)));
        cost = uint64(-held) * 5e5;
        raw = int64(cost + cost / lev);
        show();
        bps = uint16(bound(bps, 1, 9000));
        brake_(bps, 0);
        p = uint32(bound(p, 45_000, 105_000));
        price(p);
        size = uint64(bound(size, 1, uint64(-held))) * 1000;
        uint64 limit = uint64(uint256(p) * 101 / 100) * 1e8;
        if (limit >= 1e13) limit = limit / 1e9 * 1e9;
        vm.prank(bot);
        try box.sell(0, true, size, limit, now_ + 1) {
            uint256 end = uint256(uint64(raw)) * 1e18 / uint64(-held) * 80 / 81 / 10; // the price that liquidates it, times 1e18
            uint256 far = end > uint256(p) * 1e18 ? (end - uint256(p) * 1e18) / p : 0;
            uint256 fresh = 1e18 * uint256(lev + 1) / lev * 80 / 81 - 1e18;
            assertLe(far * 10_000, fresh * bps + 1e8);
            uint256 value = uint256(uint64(-held)) * p * 10;
            uint256 left = uint64(raw) > value ? uint64(raw) - value : 0;
            uint256 rest = (uint256(uint64(-held)) - size / 1000) * p * 10;
            assertTrue(rest + uint256(p) * 10 >= left * lev || uint256(size) * p <= 11e8 + uint256(p) * 2000);
        } catch {}
    }

    /// Up at the brake's own end: a price that liquidates is always called danger, whatever the owner's part is.
    function testFuzz_at_the_price_that_liquidates_the_brake_always_acts(uint16 bps, uint32 lev_, uint32 n, uint16 over) public {
        leverage(uint32(bound(lev_, 1, 5)));
        held = -int64(uint64(bound(n, 100, 1000)));
        cost = uint64(-held) * 5e5;
        raw = int64(cost + cost / lev);
        show();
        brake_(uint16(bound(bps, 1, 9000)), 0);
        uint256 end = uint256(uint64(raw)) * 80 / 81 / uint64(-held) / 10 + 1;
        price(end + bound(over, 0, 5000));
        (uint64 size, uint64 limit) = box.sellable(true);
        assertGt(size, 0);
        assertLe(uint256(limit) * 100, mark * 1e8 * 101);
    }

    /// The numbers of a big one: no rule may stop because of a sum that does not fit.
    function testFuzz_the_rules_work_for_a_big_short_too(uint64 dollars) public {
        dollars = uint64(bound(dollars, 100, 5_000_000));
        (held, cost, raw) = (-int64(dollars * 2), dollars * 1e6, int64(dollars * 15e5));
        show();
        takeProfit(2000, 10_000);
        brake_(6700, type(uint128).max);
        price(44_000);
        (uint64 size,) = box.sellable(false);
        assertEq(size, dollars * 2000);
        price(57_000);
        (size,) = box.sellable(true);
        assertGt(size, 0);
        assertGt(box.missingMargin(), 0);
    }

    // ---- rounding ----

    /// Every price it gives is one the exchange takes: whole, or five digits that count, and never over what the rule allows.
    function testFuzz_prices_are_rounded_down_to_the_exchanges_steps(uint64 p, uint16 above) public {
        open();
        uint256 raw10 = bound(p, 10, 20_000_000); // HyperCore's own price, one decimal
        above = uint16(bound(above, 0, 1000));
        MockRead(address(0x806)).set(abi.encode(uint32(3)), abi.encode(raw10));
        (, uint64 limit) = box.closeQuote(above);
        uint256 want = raw10 * 1e7 * (10_000 + above) / 10_000;
        assertLe(limit, want);
        assertGt(uint256(limit) * 10_001, want * 9_999 - 1e11 * (want < 1e11 ? 1 : 0));
        if (limit % 1e8 != 0) {
            assertEq(limit % 1e7, 0);
            assertLt(limit / 1e7, 100_000);
        }
    }

    /// A sale can fill at the limit or anything over it, so what counts is the mark price when the limit is lower, and always rounded up.
    function test_an_order_counts_at_the_mark_or_at_a_higher_limit() public {
        prices(50_001, 50_001);
        uint64[3] memory limits = [uint64(49_600e8), 50_001e8, 50_400e8];
        for (uint256 i; i < 3; i++) {
            uint256 had = box.allowance();
            vm.prank(bot);
            box.buy(uint64(i), 21_000, limits[i], now_ + 1);
            // 0.00021 x 50,001 = 10.50021, and x 50,400 = 10.584
            assertEq(had - box.allowance(), i < 2 ? 10_500_210 : 10_584_000);
            time(40_000);
        }
        no("under $10"); // $10.0002 at the mark, $9.92 at the limit
        vm.prank(bot);
        box.buy(3, 20_000, 49_600e8, now_ + 1);
        prices(50_001, 50_001);
        MockRead(address(0x806)).set(abi.encode(uint32(3)), abi.encode(uint256(500_001))); // 50,000.1: 10.500021
        vm.startPrank(owner);
        box.setAllowance(10_500_020);
        vm.stopPrank();
        no("over the allowance");
        vm.prank(bot);
        box.buy(3, 21_000, 49_600e8, now_ + 1);
        vm.prank(owner);
        box.setAllowance(10_500_021);
        vm.prank(bot);
        box.buy(3, 21_000, 49_600e8, now_ + 1);
        MockRead(address(0x806)).set(abi.encode(uint32(3)), abi.encode(uint256(500_010)));
        time(40_000);
        vm.prank(owner);
        box.setAllowance(1e9);
        vm.prank(bot);
        box.buy(4, 21_000, 50_123e8, now_ + 1); // 10.52583
        assertEq(box.allowance(), 1e9 - 10_525_830);
    }

    // ---- fees that wait for a higher price ----

    function test_everything_off_changes_nothing() public {
        assertEq(box.buyable(false), type(uint256).max);
        no("the dip rule is off");
        add(true, 20, 50_000);
        add(false, 100, 50_000);
        assertEq(box.waiting(), 0);
    }

    function test_part_of_the_fees_waits_and_is_opened_high() public {
        average(100);
        rise(1000, 4000); // 40% waits for 10% over the average
        box.observe();
        watch(50, 2 * HOUR);
        assertEq(box.buyable(false), 60e6);
        no("those fees have to wait");
        add(false, 122, 50_000);
        add(false, 120, 50_000);
        assertEq(box.waiting(), 40e6);
        free(40e6);
        time(40_000);
        no("those fees have to wait");
        add(false, 11, 50_000);
        free(140e6);
        assertEq(box.buyable(false), 60e6);

        price(54_999);
        no("the price is not high enough");
        add(true, 20, 54_999);
        prices(55_500, 54_999); // the oracle has to be there too
        no("the price is not high enough");
        add(true, 20, 55_500);
        price(55_100);
        no("the price is not high enough"); // and the worst price it would get
        add(true, 20, 54_999);
        assertEq(box.buyable(true), 40e6);
        no("those fees have to wait");
        add(true, 82, 55_100);
        add(true, 60, 55_100);
        assertApproxEqAbs(box.waiting(), 10e6, 1e6);
        assertEq(box.buys(), 2);
    }

    function test_all_of_the_fees_can_wait() public {
        average(100);
        rise(1000, 10_000);
        box.observe();
        watch(50, 2 * HOUR);
        no("those fees have to wait");
        add(false, 11, 50_000);
        price(55_000);
        assertEq(box.buyable(true), 100e6);
        add(true, 200, 55_000);
        assertEq(box.waiting(), 0);
    }

    function testFuzz_what_waits_is_never_used_by_a_normal_order(uint64[8] memory money, uint16 hold, uint8[8] memory part, uint8[8] memory off) public {
        hold = uint16(bound(hold, 1, 9_999));
        average(100);
        rise(1000, hold);
        uint256 f;
        uint256 used;
        uint256 come;
        for (uint256 i; i < 8; i++) {
            uint256 more = bound(money[i], 0, 500e6);
            (f, come) = (f + more, come + more);
            free(uint64(f));
            uint256 most = box.buyable(false) * bound(part[i], 1, 100) / 100;
            if (most < 12e6) continue;
            uint256 before = box.allowance();
            uint256 limit = 50_000 - bound(off[i], 0, 5) * 100;
            add(false, (most * 2 / 1e6 - 1) * limit / 50_000, limit); // a limit under the mark counts at the mark
            uint256 margin = (before - box.allowance() + 1) / 2;
            (f, used) = (f - margin, used + margin);
            assertGe(f, box.waiting());
            assertLe(used * 10_000, come * (10_000 - uint256(hold)) + 10_000);
            time(40_000);
        }
    }

    // ---- the trend ----

    function test_opens_only_under_the_average_and_buys_all_back_over_it() public {
        average(100);
        trend(200, 24);
        no("the average is not ready");
        add(false, 20, 50_000);
        box.observe();
        watch(50, 2 * HOUR);
        price(49_001);
        no("the trend is not down");
        add(false, 20, 49_001);
        prices(48_900, 49_001);
        no("the trend is not down");
        add(false, 20, 48_900);
        price(49_000);
        add(false, 20, 49_000);

        (held, cost, raw) = (-200, 98e6, 147e6);
        show();
        time(40_000);
        price(50_999);
        no("the trend is not up");
        coverTrend(200_000, 50_999e8);
        prices(51_100, 50_999);
        no("the trend is not up");
        coverTrend(200_000, 51_100e8);
        price(51_000);
        (uint64 size, uint64 limit) = box.sellableTrend();
        assertEq(size, 200_000);
        assertEq(limit, 51_510e8);
        no("price too high");
        coverTrend(200_000, 51_511e8);
        no("size");
        coverTrend(201_000, 51_510e8);
        coverTrend(200_000, 51_510e8);
        assertEq(
            lane.last(),
            abi.encodePacked(hex"01010104", abi.encode(1, now_ + 15_000, 3, true, uint64(51_510e8), 200_000, true, 3), abi.encode(box.sellCloid(0)))
        );
        (held, cost, raw) = (0, 0, 0);
        show();
        time(40_000);
        price(45_000);
        no("resting after a purchase");
        add(false, 20, 45_000);
        for (uint256 i; i < 12; i++) {
            watch(1, 2 * HOUR);
        }
        add(false, 20, 45_000);
    }

    /// A bot that wants to burn the money: two purchases by the trend are at least the rest apart.
    function testFuzz_a_bad_bot_cannot_trade_in_turns(uint16[60] memory moves) public {
        average(100);
        trend(200, 24);
        box.observe();
        watch(50, 2 * HOUR);
        uint256 last;
        for (uint256 i; i < 60; i++) {
            uint256 p = 45_000 + uint256(moves[i]) % 11_000;
            price(p);
            time(HOUR);
            try box.observe() {} catch {}
            if (held != 0) {
                try box.sellableTrend() returns (uint64 size, uint64 limit) {
                    coverTrend(size, limit);
                    (last, held, cost, raw) = (now_ / 1000, 0, 0, 0);
                } catch {}
            } else {
                try box.buyable(false) {
                    add(false, 100, p);
                    if (last != 0) assertGe(now_ / 1000 - last, 24 hours);
                    (held, cost, raw) = (-200, 100e6, 150e6);
                } catch {}
            }
            show();
        }
    }
}
