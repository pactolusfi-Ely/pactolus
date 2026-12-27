// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {HomeAccount} from "../src/HomeAccount.sol";
import {HomeAccount2} from "../src/HomeAccount2.sol";
import {FeeRoad} from "../src/FeeRoad.sol";
import {FeeBox} from "../src/FeeBox.sol";
import {Token} from "./FeeRoad.t.sol";
import {EL, DEPLOYER, MockPool, MockCheck} from "./FeeBox.t.sol";
import {HY, HROUTER, WRITER, MockWriter, MockReads, MockHyperRouter, DepositVault} from "./HomeAccount.t.sol";

/// HomeAccount.t.sol again for the second version, and what is new: shorts.
contract HomeAccount2Test is Test {
    HomeAccount2 home;
    address user = makeAddr("user");
    address bot = makeAddr("bot");
    MockWriter writer = MockWriter(WRITER);
    uint32[] assets;
    FeeRoad road;

    // HyperCore: free cash, and one BTC long
    int64 cash;
    int64 held;
    uint64 cost;
    uint64 constant MARK = 500_000; // $50,000 with 5 size decimals

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.etch(EL, type(Token).runtimeCode);
        vm.etch(HY, type(Token).runtimeCode);
        vm.etch(WRITER, type(MockWriter).runtimeCode);
        vm.etch(HROUTER, type(MockHyperRouter).runtimeCode);
        address[4] memory reads = [address(0x803), address(0x806), address(0x80F), address(0x813)];
        for (uint256 i; i < 4; i++) {
            vm.etch(reads[i], type(MockReads).runtimeCode);
        }
        assets.push(3);
        assets.push(4);
        vm.chainId(998);
        home = new HomeAccount2(user, bot, assets);
        FeeRoad r = new FeeRoad(user, address(home));
        road = FeeRoad(home.road());
        vm.etch(address(road), address(r).code);
        vm.deal(bot, 1 ether);
        show(0);
    }

    /// other: value of a position the contract is not told about
    function show(int64 other) internal {
        int64 value = cash + held * int64(MARK) + other;
        MockReads(address(0x80F)).set(abi.encode(uint32(0), address(home)), abi.encode(value, uint64(0), uint64(0), cash));
        MockReads(address(0x813)).set(
            abi.encode(address(home), uint32(3)), abi.encode(held, cost, int64(0), uint32(2), true)
        );
        MockReads(address(0x813)).set(
            abi.encode(address(home), uint32(4)), abi.encode(int64(0), uint64(0), int64(0), uint32(2), true)
        );
        MockReads(address(0x806)).set(abi.encode(uint32(3)), abi.encode(MARK));
        MockReads(address(0x806)).set(abi.encode(uint32(4)), abi.encode(uint64(16_000)));
        free(type(uint64).max);
    }

    function free(uint64 n) internal {
        MockReads(address(0x803)).set(abi.encode(address(home)), abi.encode(n));
    }

    /// fees that came over the road
    function moved(uint256 n) internal {
        vm.store(address(road), bytes32(0), bytes32(n));
        assertEq(road.moved(), n);
    }

    function pull() internal returns (uint256) {
        vm.prank(bot);
        return home.pull();
    }

    // ---- what is profit ----

    function test_the_road_is_the_one_everybody_works_out() public view {
        bytes32 h = keccak256(abi.encodePacked(type(FeeRoad).creationCode, abi.encode(user, address(home))));
        assertEq(home.road(), vm.computeCreate2Address(0, h, DEPLOYER));
    }

    function test_fees_and_paper_gains_are_no_profit() public {
        moved(50e6);
        cash = 50e6;
        show(0);
        assertEq(home.profit(), 0);
        // 0.002 BTC bought at 45,000 with them: $10 up on paper
        (cash, held, cost) = (-40e6, 200, 90e6);
        show(0);
        assertEq(home.profit(), 0);
        vm.expectRevert(HomeAccount2.NoProfit.selector);
        pull();
        // half of it sold at 50,000: $5 are real, minus 5 cents of trading fees
        (cash, held, cost) = (995e4, 100, 45e6);
        show(0);
        assertEq(home.profit(), 495e4);
        assertEq(pull(), 495e4);
        assertEq(
            writer.last(),
            abi.encodePacked(
                hex"0100000d",
                abi.encode(0x2000000000000000000000000000000000000000, address(0), 0, type(uint32).max, 0, 495e6)
            )
        );
        assertEq(writer.from(), address(home));
    }

    function test_earlier_losses_come_first_and_the_owners_own_money_stays() public {
        moved(50e6);
        cash = 48e6;
        show(0);
        assertEq(home.profit(), -2e6);
        cash = 58e6;
        show(0);
        assertEq(home.profit(), 8e6);
        vm.prank(user);
        home.setKept(5e6);
        assertEq(pull(), 3e6);
    }

    function test_not_more_than_is_free_and_not_less_than_the_least() public {
        cash = 10e6;
        show(0);
        free(999_999);
        vm.expectRevert(HomeAccount2.NoProfit.selector);
        pull();
        free(3e6);
        assertEq(pull(), 3e6);
    }

    function test_a_position_it_does_not_know_stops_the_way_home() public {
        cash = 30e6;
        for (int64 i = -1; i < 2; i += 2) {
            show(i * 5e6);
            vm.expectRevert(HomeAccount2.OtherPosition.selector);
            pull();
        }
        // neither a short nor a long hides another one
        for (int64 i = -1; i < 2; i += 2) {
            (held, cost) = (i * 100, 50e6);
            show(5e6);
            vm.expectRevert(HomeAccount2.OtherPosition.selector);
            pull();
        }
    }

    /// Only what was closed counts, not what is won or lost on paper.
    function test_a_short_and_its_paper_gain_are_no_profit() public {
        moved(50e6);
        // $50 of fees, 0.002 BTC sold at 55,000: the $110 are in the cash. $10 up on paper
        (cash, held, cost) = (160e6, -200, 110e6);
        show(0);
        assertEq(home.profit(), 0);
        vm.expectRevert(HomeAccount2.NoProfit.selector);
        pull();
        // half of it bought back at 50,000: $5 are real, minus 5 cents of trading fees
        (cash, held, cost) = (10995e4, -100, 55e6);
        show(0);
        assertEq(home.profit(), 495e4);
        assertEq(pull(), 495e4);
        // funding received counts, funding paid too
        cash = 10995e4 + 1e6;
        show(0);
        assertEq(home.profit(), 595e4);
    }

    function test_a_short_in_the_red_and_a_long_beside_it() public {
        moved(50e6);
        (cash, held, cost) = (140e6, -200, 90e6); // sold at 45,000: $10 down on paper
        show(0);
        assertEq(home.profit(), 0);
        // and 0.01 ETH bought for $20, worth $16
        cash -= 20e6;
        show(16e6);
        MockReads(address(0x813)).set(
            abi.encode(address(home), uint32(4)), abi.encode(int64(100), uint64(20e6), int64(0), uint32(2), true)
        );
        MockReads(address(0x806)).set(abi.encode(uint32(4)), abi.encode(uint64(160_000)));
        assertEq(home.profit(), 0);
    }

    /// Longs and shorts opened, closed in parts and reversed at moving prices: `profit` is always what was realised, and nothing else.
    function testFuzz_profit_is_what_was_realised_in_both_directions(int16[10] memory trades, uint16[10] memory prices) public {
        moved(1000e6);
        cash = 1000e6;
        int256 real;
        for (uint256 i; i < 10; i++) {
            int64 p = int64(uint64(bound(prices[i], 300_000, 700_000)));
            int64 n = int64(trades[i]) % 300;
            if (held != 0 && (n < 0) != (held < 0)) {
                if ((n < 0 ? -n : n) > (held < 0 ? -held : held)) n = -held;
                int64 part = int64(uint64(uint256(cost) * uint64(n < 0 ? -n : n) / uint64(held < 0 ? -held : held)));
                real += held > 0 ? int256(-n) * p - part : int256(part) - int256(n) * p;
                cost -= uint64(part);
            } else {
                cost += uint64((n < 0 ? -n : n) * p);
            }
            cash -= n * p;
            held += n;
            show(0);
            assertEq(home.profit(), real);
        }
    }

    function test_only_the_owner_closes_and_only_the_other_way() public {
        vm.prank(user);
        home.closeShort(3, 21_000, 51_000e8);
        assertEq(writer.last(), abi.encodePacked(hex"01000001", abi.encode(3, true, 51_000e8, 21_000, true, 3, 0)));
        for (uint256 i; i < 2; i++) {
            vm.expectRevert(HomeAccount2.NotOwner.selector);
            vm.prank(i == 0 ? bot : makeAddr("thief"));
            home.closeShort(3, 21_000, 51_000e8);
        }
        vm.chainId(99801);
        vm.expectRevert(HomeAccount2.WrongChain.selector);
        vm.prank(user);
        home.closeShort(3, 21_000, 51_000e8);
        assertEq(home.version(), 2);
    }

    /// HyperEVM's normal blocks have room for 3 million gas, and it has to fit into one.
    function test_it_fits_into_a_block_of_HyperEVM() public {
        bytes memory code = abi.encodePacked(type(HomeAccount2).creationCode, abi.encode(user, bot, assets));
        uint256 before = gasleft();
        address at;
        assembly {
            at := create2(0, add(code, 32), mload(code), 0)
        }
        assertTrue(at != address(0));
        assertLt(before - gasleft() + 21_000 + code.length * 16, 2_900_000);
    }

    function test_no_road_no_profit_and_no_blind_answer() public {
        cash = 10e6;
        show(0);
        vm.etch(address(0x803), "");
        vm.expectRevert(HomeAccount2.CannotRead.selector);
        pull();
        vm.etch(address(road), "");
        vm.expectRevert(HomeAccount2.NoRoad.selector);
        pull();
    }

    // ---- never twice ----

    function test_the_same_profit_is_asked_for_once() public {
        cash = 10e6;
        show(0);
        assertEq(pull(), 10e6);
        vm.warp(block.timestamp + 59 minutes);
        vm.expectRevert(HomeAccount2.OnItsWay.selector); // HyperCore still shows it
        pull();
        Token(HY).mint(address(home), 10e6); // it has come
        cash = 0;
        show(0);
        vm.expectRevert(HomeAccount2.NoProfit.selector);
        pull();
        cash = 2e6;
        show(0);
        assertEq(pull(), 2e6);
        assertEq(home.pulled(), 12e6);
    }

    function test_ten_seconds_between_two_withdrawals_also_when_somebody_sends_usdc_here() public {
        cash = 10e6;
        show(0);
        pull();
        Token(HY).mint(address(home), 10e6); // a stranger's: HyperCore has not obeyed yet and still shows the profit
        vm.expectRevert(HomeAccount2.OnItsWay.selector);
        pull();
        vm.warp(block.timestamp + 10);
        pull();
    }

    function test_what_the_owner_took_out_here_does_not_count_as_still_missing() public {
        cash = 10e6;
        show(0);
        pull();
        Token(HY).mint(address(home), 10e6);
        vm.prank(user);
        home.exit(HY, user);
        cash = 3e6;
        show(0);
        vm.warp(block.timestamp + 10);
        assertEq(pull(), 3e6);
    }

    function test_no_permission_stays_with_a_vault_that_takes_less() public {
        (DepositVault v,) = _elysium();
        v.cheat(0, 40);
        Token(EL).mint(address(home), 5e6);
        _invest();
        assertEq(Token(EL).allowance(address(home), address(v)), 0);
        assertGt(Token(EL).balanceOf(address(home)), 0);
    }

    function test_a_withdrawal_that_never_came_is_given_up_after_an_hour() public {
        cash = 10e6;
        show(0);
        pull();
        vm.warp(block.timestamp + 1 hours);
        assertEq(pull(), 10e6);
        assertEq(home.pulled(), 10e6);
    }

    /// Fees in, trades with gain and loss, pulls in any order: what goes home never exceeds the gains made so far, if nobody gives.
    function testFuzz_only_gains_go_home(int32[12] memory steps) public {
        int256 gains;
        int256 most;
        uint256 out;
        for (uint256 i; i < 12; i++) {
            int64 x = int64(steps[i]) % 20e6;
            if (i % 3 == 0) {
                uint64 fees = uint64(x < 0 ? -x : x);
                moved(road.moved() + fees);
                cash += int64(fees);
            } else {
                if (x < -cash) x = -cash;
                cash += x;
                gains += x;
                if (gains > most) most = gains;
            }
            show(0);
            vm.warp(block.timestamp + 11);
            vm.prank(bot);
            try home.pull() returns (uint256 n) {
                out += n;
                cash -= int64(uint64(n));
                Token(HY).mint(address(home), n);
                show(0);
            } catch {}
            assertLe(int256(out), most);
            assertGe(cash + int256(out), int256(road.moved()) + gains);
        }
    }

    // ---- HyperEVM to Elysium ----

    function test_send_goes_to_itself_and_the_rest_of_the_ticket_to_the_caller() public {
        Token(HY).mint(address(home), 7e6);
        vm.prank(bot);
        assertEq(home.send{value: 7e14}(300_000, 1e9), 7e6);
        MockHyperRouter r = MockHyperRouter(HROUTER);
        assertEq(r.to(), address(home));
        assertEq(r.refundTo(), bot);
        assertEq(r.amount(), 7e6);
        assertEq(r.cost(), 4e14);
        assertEq(home.sent(), 7e6);
        vm.expectRevert(HomeAccount2.NoProfit.selector);
        vm.prank(bot);
        home.send{value: 7e14}(300_000, 1e9);
    }

    function test_a_ticket_too_small_to_arrive_is_refused() public {
        Token(HY).mint(address(home), 7e6);
        uint256[3] memory gas_ = [uint256(299_999), 300_000, 300_000];
        uint256[3] memory bid = [uint256(1e9), 0.2 gwei - 1, 1e9];
        uint256[3] memory value = [uint256(1e15), 1e15, 3e14];
        for (uint256 i; i < 3; i++) {
            vm.expectRevert(HomeAccount2.Ticket.selector);
            vm.prank(bot);
            home.send{value: value[i]}(gas_[i], bid[i]);
        }
        MockHyperRouter(HROUTER).setLazy(true);
        vm.expectRevert(HomeAccount2.NotMoved.selector);
        vm.prank(bot);
        home.send{value: 7e14}(300_000, 1e9);
    }

    // ---- into the vault ----

    function _elysium() internal returns (DepositVault v, FeeBox box) {
        vm.chainId(99801);
        v = new DepositVault(address(new MockPool()));
        box = new FeeBox(user, address(v), bot, address(home));
        v.mint(user, 1000e18);
        vm.startPrank(user);
        box.park(1000e18);
        home.setFeeBox(box);
        vm.stopPrank();
        assertEq(box.road(), home.road());
    }

    function _invest() internal returns (uint256) {
        vm.prank(bot);
        return home.invest(type(uint256).max, 0);
    }

    function test_profit_becomes_shares_of_the_owners_fee_box() public {
        (DepositVault v, FeeBox box) = _elysium();
        Token(EL).mint(address(home), 5e6);
        assertEq(_invest(), 5e18);
        assertEq(v.balanceOf(address(box)), 1005e18);
        assertEq(home.invested(), 5e6);
        assertEq(Token(EL).allowance(address(home), address(v)), 0);
        vm.prank(user);
        box.leave(user);
        assertEq(v.balanceOf(user), 1005e18);
    }

    function test_in_parts() public {
        (DepositVault v, FeeBox box) = _elysium();
        Token(EL).mint(address(home), 5e6);
        vm.startPrank(bot);
        home.invest(2e6, 0);
        assertEq(Token(EL).balanceOf(address(home)), 3e6);
        assertEq(v.balanceOf(address(box)), 1002e18);
        vm.expectRevert(HomeAccount2.NoProfit.selector);
        home.invest(0, 0);
        home.invest(9e6, 0);
        assertEq(home.invested(), 5e6);
    }

    function test_a_bad_price_or_a_bad_vault_gets_nothing() public {
        (DepositVault v,) = _elysium();
        Token(EL).mint(address(home), 5e6);
        uint160 p = v.root(100);
        v.set(p, p, uint64(block.timestamp - 15 minutes - 1));
        vm.expectRevert(HomeAccount2.OldPrice.selector);
        _invest();
        for (uint256 i; i < 2; i++) {
            v.set(p, uint160(uint256(p) * (i == 0 ? 10_060 : 9_940) / 10_000), uint64(block.timestamp));
            vm.expectRevert(HomeAccount2.PriceMoved.selector);
            _invest();
        }
        v.set(p, p, uint64(block.timestamp));
        MockCheck(v.oracle()).set(true);
        vm.expectRevert("CheckDisagrees");
        _invest();
        MockCheck(v.oracle()).set(false);
        v.cheat(200, 100);
        vm.expectRevert(HomeAccount2.Slippage.selector);
        _invest();
        vm.expectRevert("Slippage");
        vm.prank(bot);
        home.invest(5e6, 5e18);
        assertEq(Token(EL).balanceOf(address(home)), 5e6);
        v.cheat(100, 40); // takes only a part: the rest stays here
        _invest();
        assertEq(Token(EL).balanceOf(address(home)), 3e6);
        assertEq(home.invested(), 2e6);
    }

    function test_only_the_owners_own_box() public {
        (DepositVault v,) = _elysium();
        FeeBox other = new FeeBox(makeAddr("other"), address(v), bot, address(home));
        vm.startPrank(user);
        vm.expectRevert(HomeAccount2.BadFeeBox.selector);
        home.setFeeBox(other);
        home.setFeeBox(FeeBox(payable(address(0))));
        vm.stopPrank();
        Token(EL).mint(address(home), 5e6);
        vm.expectRevert(HomeAccount2.BadFeeBox.selector);
        _invest();
    }

    // ---- who may what ----

    function testFuzz_the_bot_has_three_words_and_a_stranger_none(address who, address to, uint64 n) public {
        vm.assume(who != user);
        bytes[9] memory calls = [
            abi.encodeCall(home.approveAgent, (to, "x")),
            abi.encodeCall(home.core, (to, 0, 0, 0, n)),
            abi.encodeCall(home.close, (3, n, n)),
            abi.encodeCall(home.exit, (HY, to)),
            abi.encodeCall(home.setBot, (to)),
            abi.encodeCall(home.setKept, (n)),
            abi.encodeCall(home.setLeast, (n)),
            abi.encodeCall(home.stop, (true)),
            abi.encodeCall(home.setFeeBox, (FeeBox(payable(to))))
        ];
        for (uint256 i; i < 9; i++) {
            for (uint256 j; j < 2; j++) {
                vm.prank(j == 0 ? bot : who);
                (bool ok, bytes memory out) = address(home).call(calls[i]);
                assertFalse(ok);
                assertEq(bytes4(out), HomeAccount2.NotOwner.selector);
            }
        }
        if (who != bot) {
            vm.startPrank(who);
            vm.expectRevert(HomeAccount2.NotBot.selector);
            home.pull();
            vm.expectRevert(HomeAccount2.NotBot.selector);
            home.send(0, 0);
            vm.chainId(99801);
            vm.expectRevert(HomeAccount2.NotBot.selector);
            home.invest(1, 0);
        }
        assertEq(writer.count(), 0);
    }

    function test_the_owner_gets_everything_out() public {
        vm.startPrank(user);
        home.core(user, 0, type(uint32).max, 0, 5e8);
        assertEq(writer.last(), abi.encodePacked(hex"0100000d", abi.encode(user, address(0), 0, type(uint32).max, 0, 5e8)));
        home.close(3, 21_000, 49_000e8);
        assertEq(writer.last(), abi.encodePacked(hex"01000001", abi.encode(3, false, 49_000e8, 21_000, true, 3, 0)));
        home.approveAgent(address(7), "box");
        assertEq(writer.last(), abi.encodePacked(hex"01000009", abi.encode(address(7), "box")));
        home.stop(true);
        Token(HY).mint(address(home), 9e6);
        vm.deal(address(home), 1 ether);
        assertEq(home.exit(HY, user), 9e6);
        home.exit(address(0), user);
        assertEq(user.balance, 1 ether);
        vm.expectRevert(HomeAccount2.NotPaid.selector);
        home.exit(HY, user);
        vm.expectRevert(HomeAccount2.BadReceiver.selector);
        home.core(address(0), 0, 0, 0, 1);
        Token(HY).mint(address(home), 1);
        Token(HY).block_(user, true);
        vm.expectRevert(HomeAccount2.NotPaid.selector);
        home.exit(HY, user);
        vm.chainId(99801);
        Token(EL).mint(address(home), 4e6);
        assertEq(home.exit(EL, address(8)), 4e6);
        vm.stopPrank();
    }

    function test_stopped_and_switched_off() public {
        cash = 10e6;
        show(0);
        vm.prank(user);
        home.stop(true);
        vm.expectRevert(HomeAccount2.IsStopped.selector);
        pull();
        vm.startPrank(user);
        home.stop(false);
        home.setBot(address(0));
        vm.stopPrank();
        vm.expectRevert(HomeAccount2.NotBot.selector);
        pull();
        vm.expectRevert(HomeAccount2.NotBot.selector);
        vm.prank(address(0));
        home.pull();
        vm.prank(user);
        home.pull(); // the owner may
    }

    function test_each_function_on_its_own_chain_and_no_other() public {
        vm.chainId(99801);
        vm.expectRevert(HomeAccount2.WrongChain.selector);
        pull();
        vm.expectRevert(HomeAccount2.WrongChain.selector);
        vm.prank(bot);
        home.send(0, 0);
        vm.startPrank(user);
        vm.expectRevert(HomeAccount2.WrongChain.selector);
        home.core(user, 0, 0, 0, 1);
        vm.expectRevert(HomeAccount2.WrongChain.selector);
        home.close(3, 1, 1);
        vm.expectRevert(HomeAccount2.WrongChain.selector);
        home.approveAgent(user, "");
        vm.stopPrank();
        vm.chainId(998);
        vm.expectRevert(HomeAccount2.WrongChain.selector);
        _invest();
        uint24[3] memory ids = [999, 99901, 1];
        for (uint256 i; i < 3; i++) {
            vm.chainId(ids[i]);
            vm.expectRevert(HomeAccount2.WrongChain.selector);
            new HomeAccount2(user, bot, assets);
        }
        vm.chainId(998);
        address[3] memory bad = [address(0), bot, address(home)];
        for (uint256 i; i < 3; i++) {
            vm.expectRevert(HomeAccount2.BadOwner.selector);
            new HomeAccount2(bad[i], bot, assets);
        }
    }
}
