// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {LongBox} from "../src/LongBox.sol";
import {ShortBox} from "../src/ShortBox.sol";
import {MockCore, MockLane, MockRead, MockRegistry} from "./Mocks.sol";

/// LongBox.t.sol, mirrored: what goes out, the limits, the owner, answers. The rules are in ShortBoxRules.t.sol.
contract ShortBoxTest is Test {
    address constant ACCOUNT = address(0xACC0);
    address owner = makeAddr("owner");
    address bot = makeAddr("bot");
    address thief = makeAddr("thief");
    MockLane lane = MockLane(address(0x3333));
    MockRegistry registry = MockRegistry(address(0x3335));
    MockCore core = MockCore(address(0xE15));
    ShortBox box;
    uint64 now_ = 1_800_000_000_000;
    uint64 constant PRICE = 49_500e8; // the mark price
    uint64 constant SIZE = 21_000; // 0.00021 BTC, $10.395

    function setUp() public {
        vm.chainId(99801);
        vm.warp(now_ / 1000);
        vm.etch(address(lane), type(MockLane).runtimeCode);
        vm.etch(address(registry), type(MockRegistry).runtimeCode);
        vm.etch(address(core), type(MockCore).runtimeCode);
        for (uint160 i; i < 3; i++) {
            vm.etch([address(0x806), address(0x807), address(0x813)][i], type(MockRead).runtimeCode);
        }
        core.set(now_, false);
        prices(495_000, 495_000);
        position(0, 1, true);
        box = new ShortBox(owner, ACCOUNT, bot, 3, 5, 40, 100e6);
    }

    function prices(uint64 mark, uint64 oracle) internal {
        MockRead(address(0x806)).set(abi.encode(uint32(3)), abi.encode(mark));
        MockRead(address(0x807)).set(abi.encode(uint32(3)), abi.encode(oracle));
    }

    function position(int64 size, uint32 leverage, bool isolated) internal {
        MockRead(address(0x813))
            .set(abi.encode(ACCOUNT, uint32(3)), abi.encode(size, uint64(0), int64(0), leverage, isolated));
    }

    function buy() internal {
        vm.prank(bot);
        box.buy(0, SIZE, PRICE, now_ + 15_000);
    }

    function no(string memory why) internal {
        vm.expectRevert(abi.encodeWithSelector(ShortBox.Refused.selector, why));
    }

    function test_it_says_that_it_is_a_short_and_a_LongBox_does_not() public {
        assertTrue(box.isShort());
        LongBox long_ = new LongBox(owner, ACCOUNT, bot, 3, 5, 40, 100e6);
        (bool ok,) = address(long_).call(abi.encodeCall(box.isShort, ()));
        assertFalse(ok);
    }

    /// One position for each account and coin: neither box does anything while the other one's is there, by any way the bot has.
    function test_a_long_and_a_short_never_meet() public {
        LongBox long_ = new LongBox(owner, ACCOUNT, bot, 3, 5, 40, 100e6);
        vm.startPrank(owner);
        box.setTakeProfit(1, 10_000);
        box.setBrake(9_000, 1e12);
        long_.setTakeProfit(1, 10_000);
        long_.setBrake(9_000, 1e12);
        vm.stopPrank();
        vm.startPrank(bot);
        position(21, 1, true);
        no("a long is open");
        box.buy(0, SIZE, PRICE, now_ + 1);
        for (uint256 i; i < 2; i++) {
            no("no short is open");
            box.sell(0, i == 1, 1000, PRICE, now_ + 1);
        }
        no("far enough from liquidation");
        box.addMargin(1);
        position(-21, 1, true);
        no("a short is open");
        long_.buy(0, SIZE, PRICE, now_ + 1);
        for (uint256 i; i < 2; i++) {
            no("no long is open");
            long_.sell(0, i == 1, 1000, PRICE, now_ + 1);
        }
        assertEq(lane.count(), 0);
    }

    // ---- What goes out ----

    function test_links_its_own_address_to_the_account() public view {
        assertEq(registry.linkOf(address(box)), uint256(uint160(ACCOUNT)));
    }

    /// The lane's own encoder on testnet made the published one (asset 3, buy, 43600, 0.0005, GTC, cloid 0). Ours is the same
    /// layout, with IOC, a cloid, and as a sale.
    function test_payload_matches_the_published_layout() public {
        bytes memory published =
            hex"010101040000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000001a2aa178d8000000000000000000000000000000000000000000000000000000000000000030000000000000000000000000000000000000000000000000000000000000001000000000000000000000000000000000000000000000000000003f724405000000000000000000000000000000000000000000000000000000000000000c350000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000020000000000000000000000000000000000000000000000000000000000000000";
        prices(436_000, 436_000);
        core.set(1_798_150_000_000 - 1, false);
        vm.prank(bot);
        box.buy(0, 50_000, 43_600e8, 1_798_150_000_000);
        published[4 + 3 * 32 + 31] = 0x00; // a sale
        published[4 + 7 * 32 + 31] = 0x03;
        bytes16 id = bytes16(box.buyCloid(0));
        for (uint256 i; i < 16; i++) {
            published[4 + 8 * 32 + 16 + i] = id[i];
        }
        assertEq(lane.last(), published);
    }

    function test_close_is_a_reduce_only_purchase() public {
        vm.prank(owner);
        box.close(SIZE, PRICE);
        assertEq(
            lane.last(),
            abi.encodePacked(
                hex"01010104",
                abi.encode(1, now_ + 60_000, 3, true, PRICE, SIZE, true, 3),
                abi.encode(box.closeCloid(0))
            )
        );
        assertTrue(box.paused());
        (uint128 cloid, uint64 size, uint64 sentAt, uint64 deadline) = box.closeAt(0);
        assertEq(cloid, box.closeCloid(0));
        assertEq(uint256(size) + sentAt + deadline, uint256(SIZE) + now_ + now_ + 60_000);
    }

    function test_leverage_goes_out_isolated() public {
        vm.prank(owner);
        box.setLeverage(5);
        assertEq(lane.last(), abi.encodePacked(hex"01010001", abi.encode(3, false, 5)));
        vm.prank(bot);
        box.sendLeverage();
        assertEq(lane.count(), 2);
    }

    // ---- The bot's limits ----

    function test_buys_once_per_number() public {
        buy();
        assertEq(lane.count(), 1);
        assertEq(box.allowance(), 100e6 - 10_395_000);
        core.set(now_ + 15_001, false);
        no("not the next order");
        vm.prank(bot);
        box.buy(0, SIZE, PRICE, now_ + 20_000);
        vm.prank(bot);
        box.buy(1, SIZE, PRICE, now_ + 20_000);
        assertTrue(box.buyCloid(0) != box.buyCloid(1) && box.buyCloid(0) != box.closeCloid(0));
    }

    function test_the_next_buy_waits_until_the_last_one_is_over() public {
        buy();
        core.set(now_ + 15_000, false);
        no("the last order is still on its way");
        vm.prank(bot);
        box.buy(1, SIZE, PRICE, now_ + 20_000);
    }

    function test_only_the_bot_buys() public {
        vm.expectRevert(ShortBox.NotBot.selector);
        vm.prank(owner);
        box.buy(0, SIZE, PRICE, now_ + 1);
        vm.prank(owner);
        box.setBot(thief);
        vm.expectRevert(ShortBox.NotBot.selector);
        buy();
    }

    /// The bot has five functions; the sales are in ShortBoxRules.t.sol.
    function test_the_bot_can_do_nothing_else() public {
        bytes[7] memory calls = [
            abi.encodeCall(box.close, (SIZE, PRICE)),
            abi.encodeCall(box.setLeverage, (5)),
            abi.encodeCall(box.pause, ()),
            abi.encodeCall(box.resume, ()),
            abi.encodeCall(box.setBot, (thief)),
            abi.encodeCall(box.setAllowance, (1e12)),
            abi.encodeCall(box.ask, ())
        ];
        for (uint256 i; i < calls.length; i++) {
            for (uint256 j; j < 2; j++) {
                vm.prank(j == 0 ? bot : thief);
                (bool ok, bytes memory out) = address(box).call(calls[i]);
                assertFalse(ok);
                assertEq(bytes4(out), ShortBox.NotOwner.selector);
            }
        }
        assertEq(lane.count(), 0);
    }

    function test_only_sales_that_open_ever_come_from_buy(uint64 size, uint64 price, uint64 wait) public {
        size = uint64(bound(size, 15_000, 250_000)); // around the limits, so that both outcomes happen
        price = uint64(bound(price, 48_500e8, 54_000e8));
        vm.prank(bot);
        try box.buy(0, size, price, now_ + wait % 40_000) {
            bytes memory p = lane.last();
            assertEq(uint8(p[4 + 3 * 32 + 31]), 0, "a sale");
            assertEq(uint8(p[4 + 6 * 32 + 31]), 0, "not reduce-only");
            assertEq(uint8(p[4 + 7 * 32 + 31]), 3, "IOC");
            assertGe(price, 49_005e8);
            assertGe(uint256(size) * price, 10e16);
            assertLe(uint256(size) * (price > PRICE ? price : PRICE), 100e16); // the higher of limit and mark
        } catch {
            assertEq(lane.count(), 0);
        }
    }

    function test_paused() public {
        vm.prank(owner);
        box.pause();
        vm.expectRevert(ShortBox.IsPaused.selector);
        buy();
        vm.prank(owner);
        box.resume();
        buy();
    }

    function test_stale_data() public {
        core.set(now_, true);
        vm.expectRevert(MockCore.NotLive.selector);
        buy();
        vm.expectRevert(MockCore.NotLive.selector);
        vm.prank(owner);
        box.setLeverage(2);
    }

    function test_unreadable_data() public {
        MockRead(address(0x807)).set("", "");
        no("HyperCore cannot be read");
        buy();
        prices(495_000, 0);
        no("no price");
        buy();
    }

    function test_price_limits() public {
        no("price too low");
        vm.prank(bot);
        box.buy(0, SIZE, 49_004e8, now_ + 1_000);
        prices(495_000, 485_000);
        no("mark and oracle too far apart");
        buy();
        prices(485_000, 495_100);
        no("mark and oracle too far apart");
        buy();
    }

    function test_size_limits() public {
        no("under $10");
        vm.prank(bot);
        box.buy(0, 20_000, PRICE, now_ + 1_000);
        no("over the allowance");
        vm.prank(bot);
        box.buy(0, 210_000, PRICE, now_ + 1_000);
        vm.prank(owner);
        box.setAllowance(0);
        no("over the allowance");
        buy();
    }

    /// Also after a liquidation: the allowance does not come back by itself.
    function test_the_allowance_is_for_all_buys_together() public {
        uint64 t = now_;
        for (uint64 i; i < 9; i++) {
            vm.prank(bot);
            box.buy(i, SIZE, PRICE, t + 1_000);
            t += 2_000;
            core.set(t, false);
        }
        no("over the allowance");
        vm.prank(bot);
        box.buy(9, SIZE, PRICE, t + 1_000);
    }

    function test_deadline() public {
        for (uint256 i; i < 2; i++) {
            no("deadline");
            vm.prank(bot);
            box.buy(0, SIZE, PRICE, i == 0 ? now_ : now_ + 30_001);
        }
    }

    function test_leverage_must_be_set_on_hypercore_first() public {
        position(0, 20, false);
        no("leverage not set on HyperCore");
        buy();
        position(0, 1, false);
        no("leverage not set on HyperCore");
        buy();
        position(5, 1, true);
        no("a long is open");
        buy();
    }

    // ---- The owner ----

    function test_leverage_1_to_5() public {
        uint32[3] memory bad = [uint32(0), 6, type(uint32).max];
        for (uint256 i; i < 3; i++) {
            no("leverage is 1 to 5");
            vm.prank(owner);
            box.setLeverage(bad[i]);
        }
        position(-1, 1, true);
        no("a position is open");
        vm.prank(owner);
        box.setLeverage(2);
        position(0, 1, true);
        buy();
        no("the last order is still on its way");
        vm.prank(owner);
        box.setLeverage(2);
        assertEq(box.leverage(), 1);
    }

    function test_close_needs_no_bot_and_no_reads() public {
        core.set(0, true);
        MockRead(address(0x806)).set("", "");
        vm.startPrank(owner);
        box.setBot(address(0));
        box.close(type(uint64).max, 1);
        box.close(5, 1);
        assertEq(box.closes(), 2);
        no("size and price");
        box.close(0, 1);
        no("size and price");
        box.close(1, 0);
    }

    function test_close_quote() public {
        position(-21, 1, true);
        (uint64 size, uint64 price) = box.closeQuote(100);
        assertEq(size, 21_000);
        assertEq(price, 49_995e8);
        prices(495_005, 495_005);
        (, price) = box.closeQuote(0);
        assertEq(price, 49_500e8); // five digits, rounded down
        position(0, 1, true);
        no("no short is open");
        box.closeQuote(100);
    }

    // ---- Answers, chain, money ----

    function test_answers_only_from_the_dispatcher_and_only_to_a_question() public {
        vm.deal(owner, 1 ether);
        vm.prank(owner);
        bytes32 id = box.ask{value: 1 ether}();
        assertTrue(box.asked(id));
        address from = box.DISPATCHER();
        address[4] memory others = [thief, owner, bot, address(0x3333)];
        for (uint256 i; i < 4; i++) {
            no("not the dispatcher");
            vm.prank(others[i]);
            box.onVerdict(id, 4, 0, 0, new bytes(65));
        }
        no("nobody asked this");
        vm.prank(from);
        box.onVerdict(keccak256("any"), 4, 0, 0, new bytes(65));
        no("signature");
        vm.prank(from);
        box.onVerdict(id, 4, 0, 0, new bytes(64));
        vm.expectEmit(address(box));
        emit ShortBox.Answer(id, 4, 0, 0, new bytes(65));
        vm.prank(from);
        box.onVerdict(id, 4, 0, 0, new bytes(65));
    }

    /// The real dispatcher passes on what anybody gives it, so an answer must not move anything.
    function test_a_forged_answer_changes_nothing() public {
        vm.prank(bot);
        bytes32 id = box.buy(0, SIZE, PRICE, now_ + 15_000);
        vm.deal(owner, 1 ether);
        vm.prank(owner);
        bytes32 question = box.ask{value: 1 ether}();
        bytes32 before = keccak256(abi.encode(box.allowance(), box.buys(), box.lastDeadline(), box.paused()));
        address from = box.DISPATCHER();
        no("nobody asked this"); // not even for our own order
        vm.prank(from);
        box.onVerdict(id, 1, 1, 1e18, new bytes(65));
        for (uint8 status; status < 8; status++) {
            vm.prank(from);
            box.onVerdict(question, status, 1, 1e18, new bytes(65));
        }
        assertEq(keccak256(abi.encode(box.allowance(), box.buys(), box.lastDeadline(), box.paused())), before);
        assertEq(lane.count(), 2);
    }

    function test_ask() public {
        uint256 cost = box.askCost();
        vm.deal(owner, 1 ether);
        no("send askCost() along");
        vm.prank(owner);
        box.ask{value: cost - 1}();
        vm.prank(owner);
        box.ask{value: cost}();
        assertEq(lane.last(), abi.encodePacked(hex"0100000b", abi.encode(3, 1)));
        assertEq(lane.value(), cost);
        (, address to, uint64 gasLimit, uint64 price,, uint256 fee,,,,,,) = lane.options();
        assertEq(to, address(box));
        assertEq(uint256(gasLimit) + price + fee, 100_000 + 2e8 + cost);
    }

    function test_every_other_chain_is_refused(uint64 id) public {
        vm.assume(id != 99801);
        vm.chainId(id);
        vm.expectRevert(ShortBox.WrongChain.selector);
        new ShortBox(owner, ACCOUNT, bot, 3, 5, 40, 100e6);
        vm.expectRevert(ShortBox.WrongChain.selector);
        buy();
        vm.startPrank(owner);
        vm.expectRevert(ShortBox.WrongChain.selector);
        box.close(1, 1);
        vm.expectRevert(ShortBox.WrongChain.selector);
        box.setLeverage(2);
        vm.expectRevert(ShortBox.WrongChain.selector);
        box.sendLeverage();
        vm.expectRevert(ShortBox.WrongChain.selector);
        box.ask();
    }

    function test_a_failed_lane_undoes_the_buy() public {
        lane.setDown(true);
        vm.expectRevert("lane down");
        buy();
        assertEq(box.buys(), 0);
        assertEq(box.allowance(), 100e6);
    }

    function test_takes_no_money() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(box).call{value: 1}("");
        assertFalse(ok);
        (ok,) = address(box).call{value: 1}(abi.encodeCall(box.sendLeverage, ()));
        assertFalse(ok);
    }
}
