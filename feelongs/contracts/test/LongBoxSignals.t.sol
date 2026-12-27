// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {LongBox} from "../src/LongBox.sol";
import {MockCore, MockLane, MockRead, MockRegistry} from "./Mocks.sol";

/// The slow average, and the two rules that need it: fees that wait for a lower price, and the trend. BTC: asset 3, 5 decimals, 40x at most.
contract LongBoxSignalsTest is Test {
    address constant ACCOUNT = address(0xACC0);
    address owner = makeAddr("owner");
    address bot = makeAddr("bot");
    MockLane lane = MockLane(address(0x3333));
    MockCore core = MockCore(address(0xE15));
    LongBox box;
    uint64 constant HOUR = 3_600_000;
    uint64 now_ = 1_800_000_000_000;
    uint32 lev = 2;
    uint64 nextBuy;
    uint64 nextSale;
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
        box = new LongBox(owner, ACCOUNT, bot, 3, 5, 40, 10_000e6);
        price(50_000);
        long_(0, 0, 0);
        vm.prank(owner);
        box.setLeverage(2);
        free(100e6);
    }

    function time(uint64 more) internal {
        now_ += more;
        core.set(now_, false);
        vm.warp(now_ / 1000);
    }

    function prices(uint256 mark, uint256 oracle) internal {
        MockRead(address(0x806)).set(abi.encode(uint32(3)), abi.encode(mark * 10));
        MockRead(address(0x807)).set(abi.encode(uint32(3)), abi.encode(oracle * 10));
    }

    function price(uint256 dollars) internal {
        prices(dollars, dollars);
    }

    function long_(int64 held, uint64 cost, int64 raw) internal {
        MockRead(address(0x813)).set(abi.encode(ACCOUNT, uint32(3)), abi.encode(held, cost, raw, lev, true));
    }

    function free(uint64 dollars) internal {
        MockRead(address(0x803)).set(abi.encode(ACCOUNT), abi.encode(dollars));
    }

    function no(string memory why) internal {
        refused = true;
        vm.expectRevert(abi.encodeWithSelector(LongBox.Refused.selector, why));
    }

    function average(uint32 hours_) internal {
        vm.prank(owner);
        box.setAverage(hours_);
    }

    /// `n` looks with `every` between them, at the price there is now
    function watch(uint256 n, uint64 every) internal {
        for (uint256 i; i < n; i++) {
            time(every);
            box.observe();
        }
    }

    function dip(uint16 below, uint16 hold) internal {
        vm.prank(owner);
        box.setDip(below, hold);
    }

    function trend(uint16 band, uint32 rest) internal {
        vm.prank(owner);
        box.setTrend(band, rest);
    }

    /// a buy worth about `dollars` at the price `p`, both whole dollars
    function buy(bool low, uint256 dollars, uint256 p) internal {
        uint64 number = nextBuy;
        uint64 size = uint64(dollars * 1e8 / p / 1000 * 1000);
        vm.prank(bot);
        if (low) box.buyDip(number, size, uint64(p * 1e8), now_ + 15_000);
        else box.buy(number, size, uint64(p * 1e8), now_ + 15_000);
        if (!refused) nextBuy++;
        refused = false;
    }

    function sellTrend(uint64 size, uint64 limit) internal {
        uint64 number = nextSale;
        vm.prank(bot);
        box.sellTrend(number, size, limit, now_ + 15_000);
        if (!refused) nextSale++;
        refused = false;
    }

    // ---- the average ----

    function test_it_is_the_mean_of_a_whole_window_and_then_slowly_forgets() public {
        no("the average is off");
        box.observe();
        refused = false;
        average(100);
        box.observe(); // the first look only starts it
        watch(25, 2 * HOUR); // 50 hours at 50,000
        (,,, bool ready,,,,,,) = box.signals();
        assertFalse(ready);
        price(60_000);
        watch(25, 2 * HOUR);
        assertApproxEqAbs(box.average(), 55_000e8, 10);
        (,,, ready,,,,,,) = box.signals();
        assertTrue(ready);
        watch(1, 2 * HOUR); // from here on: one more look counts 2 of 100 hours
        assertApproxEqAbs(box.average(), 55_100e8, 10);
    }

    function test_anybody_may_look_but_not_often_and_the_price_is_not_theirs() public {
        average(100);
        box.observe();
        time(2 * HOUR - 1);
        no("looked already");
        box.observe();
        refused = false;
        time(1);
        vm.prank(makeAddr("stranger"));
        box.observe();
        assertEq(box.average(), 50_000e8);
        core.set(now_, true);
        vm.expectRevert(MockCore.NotLive.selector);
        box.observe();
    }

    function test_too_long_without_a_look_and_it_starts_over() public {
        average(100);
        dip(1000, 5000);
        box.observe();
        watch(50, 2 * HOUR);
        price(40_000);
        assertGt(box.buyable(true) + 1, 0);
        time(10 * HOUR + 1);
        no("the average is not ready");
        box.buyable(true);
        refused = false;
        box.observe();
        assertEq(box.average(), 40_000e8);
        no("the average is not ready");
        box.buyable(true);
        refused = false;
    }

    function test_it_takes_the_oracle_price_and_a_new_window_forgets_the_old_one() public {
        average(100);
        prices(60_000, 50_000);
        box.observe();
        assertEq(box.average(), 50_000e8);
        watch(50, 2 * HOUR);
        average(50);
        assertEq(box.average(), 0);
        price(40_000);
        box.observe();
        assertEq(box.average(), 40_000e8);
        (,,, bool ready,,,,,,) = box.signals();
        assertFalse(ready);
    }

    function testFuzz_the_average_stays_between_the_prices(uint16[20] memory p, uint32[20] memory gaps) public {
        average(48);
        box.observe();
        (uint256 low, uint256 high) = (50_000, 50_000);
        for (uint256 i; i < 20; i++) {
            uint256 q = 20_000 + uint256(p[i]);
            (low, high) = (q < low ? q : low, q > high ? q : high);
            price(q);
            watch(1, uint64(bound(gaps[i], 48 * HOUR / 50, 6 * HOUR)));
            assertGe(box.average() + 100, low * 1e8);
            assertLe(box.average(), high * 1e8);
        }
    }

    function test_settings_only_by_the_owner_and_only_ones_that_make_sense() public {
        vm.startPrank(bot);
        vm.expectRevert(LongBox.NotOwner.selector);
        box.setAverage(1);
        vm.expectRevert(LongBox.NotOwner.selector);
        box.setDip(1, 1);
        vm.expectRevert(LongBox.NotOwner.selector);
        box.setTrend(100, 1);
        vm.stopPrank();
        no("at most 2400 hours");
        average(2401);
        refused = false;
        no("a rule needs the average");
        dip(1000, 5000);
        refused = false;
        no("a rule needs the average");
        trend(200, 24);
        refused = false;
        average(24);
        uint16[4] memory a = [uint16(0), 1, 5001, 1];
        uint16[4] memory b = [uint16(1), 0, 1, 10_001];
        for (uint256 i; i < 4; i++) {
            no("price and part");
            dip(a[i], b[i]);
            refused = false;
        }
        uint16[5] memory c = [uint16(0), 100, 99, 5001, 100];
        uint32[5] memory d = [uint32(1), 0, 1, 1, 2401];
        for (uint256 i; i < 5; i++) {
            no("band and rest");
            trend(c[i], d[i]);
            refused = false;
        }
        dip(1000, 5000);
        no("dip and trend want the opposite");
        trend(200, 24);
        refused = false;
        no("a rule needs the average");
        average(0);
        refused = false;
        dip(0, 0);
        trend(200, 24);
        no("dip and trend want the opposite");
        dip(1000, 5000);
        refused = false;
        no("a rule needs the average");
        average(0);
        refused = false;
    }

    // ---- fees that wait for a lower price ----

    function test_everything_off_changes_nothing() public {
        assertEq(box.buyable(false), type(uint256).max);
        no("the dip rule is off");
        box.buyable(true);
        refused = false;
        no("the dip rule is off");
        buy(true, 20, 50_000);
        no("the trend rule is off");
        box.sellableTrend();
        refused = false;
        buy(false, 100, 50_000);
        assertEq(box.waiting(), 0);
    }

    function test_part_of_the_fees_waits_and_is_bought_low() public {
        average(100);
        dip(1000, 4000); // 40% waits for 10% under the average
        box.observe();
        watch(50, 2 * HOUR);
        assertEq(box.buyable(false), 60e6); // of $100 free
        no("those fees have to wait");
        buy(false, 122, 50_000);
        buy(false, 120, 50_000); // $60 at 2x, so $40 waits
        assertEq(box.waiting(), 40e6);
        free(40e6);
        time(40_000);
        assertEq(box.buyable(false), 0);
        no("those fees have to wait");
        buy(false, 10, 50_000);
        free(140e6); // $100 of new fees: the first $40 still wait
        assertEq(box.buyable(false), 60e6);

        price(45_001);
        no("the price is not low enough");
        buy(true, 20, 45_001);
        prices(44_500, 45_001); // the oracle has to be there too
        no("the price is not low enough");
        buy(true, 20, 44_500);
        price(44_900);
        no("the price is not low enough"); // and the worst price it would pay
        buy(true, 20, 45_001);
        assertEq(box.buyable(true), 40e6);
        no("those fees have to wait");
        buy(true, 82, 45_000);
        buy(true, 60, 45_000);
        assertApproxEqAbs(box.waiting(), 10e6, 1e6);
        assertEq(box.buys(), 2);
    }

    function test_all_of_the_fees_can_wait() public {
        average(100);
        dip(1000, 10_000);
        box.observe();
        watch(50, 2 * HOUR);
        no("those fees have to wait");
        buy(false, 10, 50_000);
        price(45_000);
        assertEq(box.buyable(true), 100e6);
        buy(true, 200, 45_000);
        assertEq(box.waiting(), 0);
    }

    function test_money_that_is_gone_does_not_wait() public {
        average(100);
        dip(1000, 5000);
        buy(false, 100, 50_000); // before the average is ready a normal buy goes on
        assertEq(box.waiting(), 50e6);
        free(20e6); // the brake used some, or the owner took it out
        time(40_000);
        box.observe();
        watch(50, 2 * HOUR);
        price(45_000);
        assertEq(box.buyable(true), 20e6);
        buy(true, 30, 45_000);
        assertApproxEqAbs(box.waiting(), 5e6, 1e6);
        dip(1000, 2000);
        assertEq(box.waiting(), 0);
    }

    function test_the_count_starts_from_what_is_really_there() public {
        average(100);
        dip(1000, 5000);
        buy(false, 100, 50_000); // $50 waits
        free(20e6); // most of it was taken out, then the brake or a sale leaves a little
        time(40_000);
        no("those fees have to wait");
        buy(false, 10, 50_000);
        free(20e6);
        average(1);
        box.observe();
        watch(50, 72_000);
        price(45_000);
        buy(true, 20, 45_000); // $10 of the $20 that are left
        assertApproxEqAbs(box.waiting(), 10e6, 1e6);
        price(50_000);
        free(110e6);
        time(40_000);
        buy(false, 98, 50_000);
        assertApproxEqAbs(box.waiting(), 59e6, 2e6);
    }

    function testFuzz_what_waits_is_never_spent_by_a_normal_buy(uint64[8] memory money, uint16 hold, uint8[8] memory part) public {
        hold = uint16(bound(hold, 1, 9_999));
        average(100);
        dip(1000, hold);
        uint256 f;
        uint256 spent;
        uint256 come;
        for (uint256 i; i < 8; i++) {
            uint256 more = bound(money[i], 0, 500e6);
            (f, come) = (f + more, come + more);
            free(uint64(f));
            uint256 most = box.buyable(false) * bound(part[i], 1, 100) / 100;
            if (most < 11e6) continue;
            uint256 before = box.allowance();
            buy(false, most * 2 / 1e6 - 1, 50_000);
            uint256 margin = (before - box.allowance() + 1) / 2;
            (f, spent) = (f - margin, spent + margin);
            assertGe(f, box.waiting());
            assertLe(spent * 10_000, come * (10_000 - uint256(hold)) + 10_000);
            time(40_000);
        }
    }

    // ---- the trend ----

    function _up() internal {
        average(100);
        trend(200, 24);
        box.observe();
        watch(50, 2 * HOUR);
    }

    function test_buys_only_over_the_average_and_sells_all_under_it() public {
        average(100);
        trend(200, 24);
        no("the average is not ready");
        buy(false, 20, 50_000);
        box.observe();
        watch(50, 2 * HOUR);
        price(50_999);
        no("the trend is not up");
        buy(false, 20, 50_999);
        prices(51_100, 50_999);
        no("the trend is not up");
        buy(false, 20, 51_100);
        price(51_000);
        buy(false, 20, 51_000);

        long_(200, 102e6, -51e6); // 0.002 BTC
        time(40_000);
        price(49_001);
        no("the trend is not down");
        box.sellableTrend();
        refused = false;
        no("the trend is not down");
        sellTrend(200_000, 49_001e8);
        prices(48_900, 49_001);
        no("the trend is not down");
        sellTrend(200_000, 48_900e8);
        price(49_000);
        (uint64 size, uint64 limit) = box.sellableTrend();
        assertEq(size, 200_000);
        assertEq(limit, 48_510e8);
        no("price too low");
        sellTrend(200_000, 48_509e8);
        no("size");
        sellTrend(201_000, 48_510e8);
        sellTrend(200_000, 48_510e8);
        assertEq(
            lane.last(),
            abi.encodePacked(hex"01010104", abi.encode(1, now_ + 15_000, 3, false, uint64(48_510e8), 200_000, true, 3), abi.encode(box.sellCloid(0)))
        );
    }

    function test_no_turns_a_rest_after_a_sale() public {
        _up();
        long_(200, 102e6, -51e6);
        price(49_000);
        sellTrend(200_000, 48_510e8);
        uint64 soldAt = box.trendSoldAt();
        assertEq(soldAt, now_ / 1000);
        long_(0, 0, 0);
        time(40_000);
        price(56_000);
        no("resting after a sale");
        buy(false, 20, 56_000);
        watch(1, 2 * HOUR);
        for (uint256 i; i < 10; i++) {
            watch(1, 2 * HOUR);
        }
        time(2 * HOUR - 40_001);
        no("resting after a sale");
        buy(false, 20, 56_000);
        time(1_001);
        buy(false, 20, 56_000);
    }

    function test_trend_sales_need_the_bot_a_long_and_no_pause() public {
        _up();
        price(49_000);
        no("no long is open");
        box.sellableTrend();
        refused = false;
        long_(200, 102e6, -51e6);
        vm.prank(owner);
        vm.expectRevert(LongBox.NotBot.selector);
        box.sellTrend(0, 200_000, 48_510e8, now_ + 15_000);
        vm.prank(owner);
        box.pause();
        vm.prank(bot);
        vm.expectRevert(LongBox.IsPaused.selector);
        box.sellTrend(0, 200_000, 48_510e8, now_ + 15_000);
        vm.prank(bot);
        vm.expectRevert(LongBox.IsPaused.selector);
        box.buyDip(0, 200_000, 48_510e8, now_ + 15_000);
        vm.expectRevert(LongBox.NotBot.selector);
        box.buyDip(0, 200_000, 48_510e8, now_ + 15_000);
    }

    /// A bot that wants to burn the money: whatever the price does, two sales by the trend are at least the rest apart with a buy between them.
    function testFuzz_a_bad_bot_cannot_trade_in_turns(uint16[60] memory moves) public {
        _up();
        uint256 lastSale;
        uint256 bought = 1;
        bool open;
        for (uint256 i; i < 60; i++) {
            price(45_000 + uint256(moves[i]) % 11_000);
            time(HOUR);
            try box.observe() {} catch {}
            long_(open ? int64(200) : int64(0), open ? 100e6 : 0, open ? -50e6 : int64(0));
            if (open) {
                try box.sellableTrend() returns (uint64 size, uint64 limit) {
                    sellTrend(size, limit);
                    if (lastSale != 0) assertGe(bought - lastSale, 24 hours);
                    (lastSale, open) = (now_ / 1000, false);
                } catch {}
            } else {
                try box.buyable(false) {
                    buy(false, 100, 45_000 + uint256(moves[i]) % 11_000);
                    if (lastSale != 0) assertGe(now_ / 1000 - lastSale, 24 hours);
                    (bought, open) = (now_ / 1000, true);
                } catch {}
            }
        }
    }
}
