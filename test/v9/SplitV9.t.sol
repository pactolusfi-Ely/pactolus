// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {PactolusSplit} from "../../src/PactolusSplit.sol";

contract Coin {
    mapping(address => uint256) public balanceOf;
    mapping(address => bool) public refused;
    function mint(address to, uint256 v) external { balanceOf[to] += v; }
    function refuse(address to, bool on) external { refused[to] = on; }
    function transfer(address to, uint256 v) external returns (bool) {
        require(!refused[to]);
        balanceOf[msg.sender] -= v;
        balanceOf[to] += v;
        return true;
    }
}

/// a payee that takes native HYPE only while it is open, and may call back while it is paid
contract Payee {
    bool public open = true;
    PactolusSplit public again;
    function set(bool o) external { open = o; }
    function callBack(PactolusSplit s) external { again = s; }
    function choose(PactolusSplit s, address to) external { s.setReceiver(to); }
    receive() external payable {
        require(open);
        if (address(again) != address(0)) { again.releaseTo(address(0), true); again.releaseTo(address(0), false); }
    }
}

contract FeeSource {
    function claimCreatorFees() external returns (uint256 a, uint256) {
        a = address(this).balance;
        (bool ok,) = msg.sender.call{value: a}("");
        require(ok);
        return (a, 0);
    }
    receive() external payable {}
}

/// two payees, each with its own account
contract SplitV9Test is Test {
    PactolusSplit split;
    Payee project;
    Payee partner;
    Coin coin;

    function setUp() public {
        (project, partner, coin) = (new Payee(), new Payee(), new Coin());
        split = new PactolusSplit(address(project), address(partner), 2000);
    }

    function _in(uint256 v) internal { vm.deal(address(split), address(split).balance + v); }

    function test_eachPayeeIsPaidOnItsOwn() public {
        for (uint256 side; side < 2; side++) {
            uint256 snap = vm.snapshotState();
            bool closed = side == 1; // the partner, or the project
            Payee shut = closed ? partner : project;
            Payee other = closed ? project : partner;
            uint256 bps = closed ? 8000 : 2000;
            shut.set(false);
            _in(10 ether);
            vm.expectRevert(PactolusSplit.TransferFailed.selector);
            split.releaseTo(address(0), closed);
            split.releaseTo(address(0), !closed);
            assertEq(address(other).balance, 10 ether * bps / 10_000);
            split.releaseTo(address(0), !closed); // nothing is paid twice
            assertEq(address(other).balance, 10 ether * bps / 10_000);
            _in(5 ether); // later fees as well
            split.releaseTo(address(0), !closed);
            assertEq(address(other).balance, 15 ether * bps / 10_000);
            assertEq(split.due(address(0), closed), 15 ether * (10_000 - bps) / 10_000);
            shut.set(true);
            split.release(address(0));
            assertEq(address(shut).balance, 15 ether * (10_000 - bps) / 10_000, "all of what waited");
            assertEq(address(split).balance, 0);
            vm.revertToState(snap);
        }
    }

    function test_tokensHaveTheirOwnAccounts() public {
        coin.mint(address(split), 1000);
        _in(1 ether);
        coin.refuse(address(partner), true);
        split.release(address(coin));
        assertEq(coin.balanceOf(address(project)), 800);
        assertEq(split.due(address(coin), true), 200);
        split.release(address(0));
        assertEq(address(partner).balance, 0.2 ether);
        coin.refuse(address(partner), false);
        split.releaseTo(address(coin), true);
        assertEq(coin.balanceOf(address(partner)), 200);
    }

    function test_aPayeeChoosesOnlyItsOwnReceiver() public {
        address safe = makeAddr("safe");
        partner.set(false);
        _in(1 ether);
        vm.expectRevert(PactolusSplit.NotPayee.selector);
        split.setReceiver(safe);
        vm.expectRevert(PactolusSplit.BadConfig.selector);
        partner.choose(split, address(split));
        partner.choose(split, safe);
        split.release(address(0));
        assertEq(safe.balance, 0.2 ether, "also what was waiting");
        assertEq(address(project).balance, 0.8 ether);
        partner.set(true);
        partner.choose(split, address(0));
        _in(1 ether);
        split.release(address(0));
        assertEq(address(partner).balance, 0.2 ether);
    }

    function test_claimPullsAndPaysBoth() public {
        FeeSource vault = new FeeSource();
        vm.deal(address(vault), 1 ether);
        split.claim(address(vault), address(0), address(coin));
        assertEq(address(project).balance, 0.8 ether);
        assertEq(address(partner).balance, 0.2 ether);
    }

    function test_claimPaysWhoeverCanBePaid() public {
        FeeSource vault = new FeeSource();
        for (uint256 i; i < 2; i++) {
            (Payee shut, Payee other) = i == 0 ? (partner, project) : (project, partner);
            shut.set(false);
            vm.deal(address(vault), 1 ether);
            uint256 had = address(other).balance;
            split.claim(address(vault), address(0), address(coin));
            assertEq(address(other).balance - had, i == 0 ? 0.8 ether : 0.2 ether);
            shut.set(true);
            split.release(address(0));
            assertEq(address(split).balance, 0);
        }
        assertEq(address(project).balance, 1.6 ether);
        assertEq(address(partner).balance, 0.4 ether);
    }

    /// a payee that uses up all gas cannot hold up the other one either: that one is paid on its own
    function test_aPayeeThatBurnsItsGas() public {
        vm.etch(address(partner), hex"5b5f56"); // an endless loop
        _in(1 ether);
        split.releaseTo{gas: 200_000}(address(0), false);
        assertEq(address(project).balance, 0.8 ether);
    }

    function test_badPayees() public {
        address self = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(PactolusSplit.BadConfig.selector);
        new PactolusSplit(address(project), self, 2000);
        self = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(PactolusSplit.BadConfig.selector);
        new PactolusSplit(self, address(partner), 2000);
        vm.expectRevert(PactolusSplit.BadConfig.selector);
        new PactolusSplit(address(project), address(partner), 10_001);
    }

    /// one account in both roles gets everything
    function test_onePayeeInBothRoles() public {
        split = new PactolusSplit(address(project), address(project), 2000);
        _in(1 ether);
        split.release(address(0));
        assertEq(address(project).balance, 1 ether);
    }

    /// any order of fees and payments, with calls back during a payment: each payee ends with exactly its part
    function testFuzz_partsAddUp(uint96[8] memory amounts, uint256 order, bool back) public {
        if (back) { partner.callBack(split); project.callBack(split); }
        uint256 all;
        for (uint256 i; i < 8; i++) {
            _in(amounts[i]);
            all += amounts[i];
            uint256 what = (order >> (2 * i)) & 3;
            if (what == 1) split.releaseTo(address(0), true);
            if (what == 2) split.releaseTo(address(0), false);
            if (what == 3) split.release(address(0));
            assertEq(split.due(address(0), true) + split.due(address(0), false), address(split).balance, "covered, and nothing left over");
        }
        split.release(address(0));
        assertEq(address(partner).balance, all * 2000 / 10_000);
        assertEq(address(project).balance, all - all * 2000 / 10_000);
        assertEq(address(split).balance, 0);
    }
}
