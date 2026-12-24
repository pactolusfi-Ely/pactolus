// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import "./CLBase.sol";
import {Vm} from "forge-std/Vm.sol";
import {CheckSellerCL} from "../../script/CheckSellerCL.s.sol";

/// deposit in the vault's ratio, release, withdraw, all in one transaction
contract QuickGuest {
    receive() external payable {}
    function go(PactolusVaultCL v, PactolusRewardSeller s, uint256 k, uint160 p, bool native) external returns (int256) {
        IERC20 q = IERC20(v.token0()); IERC20 h = IERC20(v.token1());
        uint256 n = CLMath.in1(q.balanceOf(address(this)), p) + h.balanceOf(address(this)) + address(this).balance;
        q.approve(address(v), type(uint256).max); h.approve(address(v), type(uint256).max);
        (uint256 a, uint256 b) = v.getTotalAmounts();
        (uint256 sh,,) = v.deposit{value: native ? b * k : 0}(a * k, b * k, 0, address(this));
        s.release();
        v.withdraw(sh, 0, 0, address(this), native);
        return int256(CLMath.in1(q.balanceOf(address(this)), p) + h.balanceOf(address(this)) + address(this).balance) - int256(n);
    }
}
/// a seller for this vault that does not work
abstract contract Sells { address public vault; address public token = 0x2ea9E66Adb86b0Ed71f79ab2e81a31147eDc3215; constructor(address v) { vault = v; } }
contract GasEater is Sells { constructor(address v) Sells(v) {} function release() external pure { while (true) {} } }
contract LongAnswer is Sells { constructor(address v) Sells(v) {} fallback() external { assembly { return(0, 1000000) } } }
contract Refuses is Sells { constructor(address v) Sells(v) {} fallback() external { revert(); } }

contract VaultCLRewardsTest is CLBase {
    PactolusRewardSeller s;
    function setUp() public override {
        super.setUp(); s = setUpRewards(true); post(P); depBalanced(alice, 200e18); skip_(31 minutes);
    }
    function _sale(uint256 ram) internal { deal(RAM, address(s), IERC20(RAM).balanceOf(address(s)) + ram); vm.prank(keeper); (uint256 sold,) = s.sell(); assertGt(sold, 0); }
    function _visit(bool native) internal returns (int256) {
        QuickGuest x = new QuickGuest(); deal(USDC, address(x), 100_000_000e6); deal(WHYPE, address(x), 1_000_000e18); vm.deal(address(x), 1_000_000e18);
        return x.go(v, s, 14, P, native);
    }
    function _saleFee(uint24 f) internal { vm.prank(HUB); (bool ok,) = address(RF).call(abi.encodeWithSignature("setFee(address,uint24)", address(RAMPOOL), f)); assertTrue(ok); }
    function _seller(address r) internal { change(PactolusVaultCLBase.Change.Rewards, abi.encode(GAUGE, RAM, r)); post(P); }

    // ---------------------------------------------------------------- proceeds belong to those who are there
    function test_quick_visits_get_nothing_of_the_proceeds() public {
        _sale(1_250e18); uint256 locked = s.locked(); uint256 n = nav(P); int256 won;
        for (uint256 i; i < 18; i++) { skip_(4 hours - 2 minutes); post(P); assertGt(s.releasable(), 0); int256 w = _visit(i % 2 == 1); assertLe(w, 0); won += w; }
        skip_(1 hours); s.release(); post(P); v.compound();
        assertEq(s.locked(), 0); assertGe(nav(P) - n, locked * 999 / 1000, "the holders have all of it");
    }
    function test_every_way_to_shares_collects_first() public {
        _sale(1_250e18); uint160 p0 = P;
        for (uint256 i; i < 5; i++) {
            skip_(1 hours); post(p0); assertGt(s.releasable(), 0);
            if (i == 0) dep(bob, usdc(1e18), 1e18);
            if (i == 1) dep(bob, 0, 1e18);
            if (i == 2) dep(bob, 100e6, 0);
            if (i == 3) { uint256 u = usdc(1e18); vm.prank(bob); v.deposit{value: 1e18}(u, 1e18, 0, bob); }
            if (i == 4) { uint256 a = v.balanceOf(alice); wd(alice, a); a = v.balanceOf(bob); wd(bob, a); assertGt(s.releasable(), 0, "leaving asks nobody"); dep(bob, usdc(10e18), 10e18); }
            assertEq(s.releasable(), 0);
        }
    }
    /// for every gas limit: the deposit fails, or what was due has been collected first
    function test_no_gas_limit_skips_the_collection() public {
        _sale(1_250e18); skip_(1 hours); post(P); assertGt(s.releasable(), 0);
        (uint256 a, uint256 b) = v.getTotalAmounts(); uint256 least; uint256 good;
        for (uint256 g = 40_000; g < 1_200_000; g += 2_500) {
            uint256 snap = vm.snapshotState();
            vm.cool(address(s)); vm.cool(address(v)); vm.cool(USDC); vm.cool(WHYPE); vm.cool(address(POOL));
            vm.prank(bob); (bool ok,) = address(v).call{gas: g}(abi.encodeCall(v.deposit, (a / 100, b / 100, 0, bob)));
            if (ok) { good++; if (least == 0) least = g; assertEq(s.releasable(), 0); }
            vm.revertToState(snap);
        }
        vm.cool(address(s)); vm.cool(address(v)); vm.cool(WHYPE); uint256 r = gasleft(); s.release(); r -= gasleft();
        console2.log("least gas of a deposit, gas of a release", least, r);
        assertGt(good, 100); assertGt(least, 3 * r);
    }
    function test_a_broken_seller_stops_no_deposit() public {
        address[3] memory r = [address(new GasEater(address(v))), address(new LongAnswer(address(v))), address(new Refuses(address(v)))];
        for (uint256 i; i < 3; i++) { _seller(r[i]); uint256 u = usdc(1e18); vm.prank(bob); v.deposit{gas: 2_000_000}(u, 1e18, 0, bob); uint256 b = v.balanceOf(bob); wd(bob, b); }
        change(PactolusVaultCLBase.Change.Rewards, abi.encode(address(0), address(0), address(0))); post(P); depBalanced(bob, 1e18);
    }

    // ---------------------------------------------------------------- the market's fee
    function test_no_sale_above_the_fee_limit_and_a_later_one_sells_all() public {
        deal(RAM, address(s), 1_000e18);
        _saleFee(25_001); vm.prank(keeper); (uint256 sold,) = s.sell(); assertEq(sold, 0); assertEq(IERC20(RAM).balanceOf(address(s)), 1_000e18);
        _saleFee(13_186); vm.prank(keeper); uint256 got; (sold, got) = s.sell(); assertEq(sold, 1_000e18);
        (uint160 r,,,,,,) = RAMPOOL.slot0(); assertGe(got, CLMath.in1(1_000e18, r) * 95 / 100);
    }
    function test_fee_limit_is_bounded() public {
        (uint160 r, int24 t, uint16 i,,, uint24 fp, bool u) = RAMPOOL.slot0();
        vm.mockCall(address(RAMPOOL), abi.encodeWithSelector(IRamsesV3Pool.slot0.selector), abi.encode(r, t, i, uint16(1801), uint16(1801), fp, u));
        vm.expectRevert(PactolusRewardSeller.BadConfig.selector); new PactolusRewardSeller(IVaultCL(address(v)), RF, RAMPOOL, RAM, r, 50_001);
        vm.expectRevert(PactolusRewardSeller.BadConfig.selector); new PactolusRewardSeller(IVaultCL(address(v)), RF, RAMPOOL, RAM, r, 0);
        assertEq(new PactolusRewardSeller(IVaultCL(address(v)), RF, RAMPOOL, RAM, r, 50_000).maxSwapFee(), 50_000);
    }

    // ---------------------------------------------------------------- another seller
    /// only a seller, a gauge and a token that belong together and to this vault
    function test_foreign_addresses_are_refused() public {
        PactolusVaultCLBase.Init memory q = init(sp()); vm.prank(owner); PactolusVaultCL w = fac.createVault(q);
        PactolusVaultCLBase.Change R = PactolusVaultCLBase.Change.Rewards; Other o = new Other(address(w), RAM, WHYPE);
        _no(PactolusVaultCLModule(address(w)), R, abi.encode(GAUGE, RAM, address(s)));        // the seller of another vault
        _no(PactolusVaultCLModule(address(w)), R, abi.encode(address(0), RAM, address(s)));   // also with claims off
        _no(m, R, abi.encode(GAUGE, RAM, address(o)));
        _no(m, R, abi.encode(GAUGE, address(0xBEEF), address(s)));                            // sells another token
        _no(m, R, abi.encode(GAUGE, RAM, address(0))); _no(m, R, abi.encode(GAUGE, RAM, address(POOL)));
        _no(m, R, abi.encode(address(new OtherGauge()), RAM, address(s)));                    // the gauge of another pool
        address[4] memory f = [address(v), address(POOL), USDC, WHYPE];
        for (uint256 i; i < 4; i++) { _no(m, PactolusVaultCLBase.Change.FeeRecipient, abi.encode(f[i])); _no(m, PactolusVaultCLBase.Change.Keeper, abi.encode(f[i])); }
        for (uint256 i; i < 6; i++) { q = init(sp()); if (i % 2 == 0) q.keeper = f[1 + i / 2]; else q.feeRecipient = f[1 + i / 2]; vm.prank(owner); vm.expectRevert(PactolusVaultCLBase.BadConfig.selector); fac.createVault(q); }
        assertEq(v.rewardSeller(), address(s)); assertEq(w.rewardSeller(), address(0)); assertEq(v.feeRecipient(), treasury);
        _seller(address(s));
    }
    function _no(PactolusVaultCLModule x, PactolusVaultCLBase.Change c, bytes memory d) internal {
        vm.prank(owner); vm.expectRevert(); x.queue(c, d); // not even announced
    }
    /// what was fine when it was announced is looked at again when it takes effect
    function test_a_change_is_checked_twice() public {
        Turns t = new Turns(address(v)); bytes memory d = abi.encode(GAUGE, RAM, address(t)); PactolusVaultCLBase.Change R = PactolusVaultCLBase.Change.Rewards;
        vm.prank(owner); m.queue(R, d); skip_(1 days); t.turn(); vm.prank(owner); vm.expectRevert(PactolusVaultCLBase.BadConfig.selector); m.execute(R, d);
        assertEq(v.rewardSeller(), address(s));
    }
    /// the check to run before a seller is announced
    function test_the_code_of_a_seller_is_compared() public {
        CheckSellerCL c = CheckSellerCL(vm.deployCode("CheckSellerCL.s.sol:CheckSellerCL")); (uint160 p, int24 t, uint16 i,,, uint24 fp, bool u) = RAMPOOL.slot0();
        vm.mockCall(address(RAMPOOL), abi.encodeWithSelector(IRamsesV3Pool.slot0.selector), abi.encode(p, t, i, uint16(1801), uint16(1801), fp, u));
        c.check(address(v), s, 25_000);
        vm.expectRevert(bytes("made for another vault")); c.check(address(fac), s, 25_000);
        vm.expectRevert(bytes("its fee limit is higher than wanted")); c.check(address(v), s, 24_999);
        bytes memory code = address(s).code; address x = makeAddr("lookalike"); vm.etch(x, code); vm.store(x, 0, vm.load(address(s), 0));
        c.check(address(v), PactolusRewardSeller(x), 25_000); code[code.length / 2] ^= 0x01; vm.etch(x, code); vm.expectRevert(); c.check(address(v), PactolusRewardSeller(x), 25_000);
        Double y = new Double(s); vm.expectRevert(bytes("its code is not that of PactolusRewardSeller")); c.check(address(v), PactolusRewardSeller(address(y)), 25_000);
        vm.store(address(s), 0, bytes32(uint256(vm.load(address(s), 0)) + (uint256(p) / 20))); vm.expectRevert(bytes("its price is over 5% from the market's average")); c.check(address(v), s, 25_000);
    }
    function test_a_replaced_seller_hands_everything_on() public {
        _sale(1_250e18); deal(RAM, address(s), 777e18); uint256 locked = s.locked();
        vm.expectRevert(PactolusRewardSeller.NotReplaced.selector); s.handOver();
        PactolusRewardSeller old = s; (uint160 r,,,,,,) = RAMPOOL.slot0(); PactolusRewardSeller n = this.newSeller(RAMPOOL, RAM, r);
        _seller(address(n)); uint256 paid = locked - old.locked();
        assertGt(old.releasable(), 0); assertEq(old.release(), 0, "pays only while the vault knows it"); assertLe(_visit(false), 0);
        vm.prank(bob); old.handOver();
        assertEq(IERC20(RAM).balanceOf(address(old)), 0); assertEq(IERC20(WHYPE).balanceOf(address(old)), 0); assertEq(old.releasable(), 0);
        assertEq(IERC20(RAM).balanceOf(address(n)), 777e18); assertEq(IERC20(WHYPE).balanceOf(address(n)), locked - paid);
        uint256 f = IERC20(WHYPE).balanceOf(treasury);
        vm.prank(keeper); (, uint256 got) = n.sell();
        assertEq(IERC20(WHYPE).balanceOf(treasury) - f, got / 10, "the fee is taken once");
        assertEq(n.locked(), locked - paid + got - got / 10); assertEq(n.releasable(), 0);
        skip_(3 days); n.release(); assertEq(n.locked(), 0); assertEq(IERC20(WHYPE).balanceOf(address(n)), 0);
        s = n; post(P); assertLe(_visit(false), 0);
        old.handOver(); // nothing left: harmless
        assertEq(n.locked(), 0);
    }
    /// a new seller that cannot use the tokens gets none; the owner can bring the old one back
    function test_hand_over_only_what_fits() public {
        _sale(1_250e18); deal(RAM, address(s), 777e18); uint256 l = s.locked();
        Other o = new Other(address(v), address(0xBEEF), USDC); change(PactolusVaultCLBase.Change.Rewards, abi.encode(GAUGE, address(0xBEEF), address(o))); post(P); s.handOver();
        assertEq(IERC20(RAM).balanceOf(address(s)), 777e18); assertEq(s.locked(), l);
        o = new Other(address(v), RAM, USDC); _seller(address(o)); s.handOver();
        assertEq(IERC20(RAM).balanceOf(address(o)), 777e18); assertEq(s.locked(), l);
        change(PactolusVaultCLBase.Change.Rewards, abi.encode(address(0), RAM, address(0))); post(P); vm.expectRevert(PactolusRewardSeller.NotReplaced.selector); s.handOver();
        change(PactolusVaultCLBase.Change.Rewards, abi.encode(address(0), RAM, address(s))); post(P); // claims off, the seller stays
        assertEq(s.releasable(), l); s.release(); assertEq(s.locked(), 0);
    }
    /// a gift to the seller is no way to delay the holders' money
    function test_gifts_do_not_delay_the_release() public {
        _sale(1_250e18); uint64 e = s.releaseEnd(); vm.prank(bob); IERC20(WHYPE).transfer(address(s), 1); s.release(); assertEq(s.releaseEnd(), e);
        skip_(1 days); uint256 g = s.locked() / 50; vm.prank(bob); IERC20(WHYPE).transfer(address(s), g); vm.prank(keeper); s.sell(); assertEq(s.releaseEnd(), e);
        skip_(3 days); s.release(); assertEq(s.locked(), 0);
    }

    // ---------------------------------------------------------------- the module, the first range
    function test_first_range_is_announced() public {
        PactolusVaultCLBase.Init memory q = init(sp()); vm.recordLogs(); vm.prank(owner); PactolusVaultCL w = fac.createVault(q);
        Vm.Log[] memory l = vm.getRecordedLogs(); bool seen;
        for (uint256 i; i < l.length; i++) if (l[i].emitter == address(w) && l[i].topics[0] == PactolusVaultCLBase.Rebalance.selector) {
            (, int24 a, int24 b,,) = abi.decode(l[i].data, (int24, int24, int24, uint256, uint256)); seen = a == w.lower() && b == w.upper();
        }
        assertTrue(seen);
    }
    function test_module_alone_does_nothing() public {
        PactolusVaultCLModule x = PactolusVaultCLModule(PactolusVaultCL(payable(fac.implementation())).module());
        assertTrue(x.initialized()); assertEq(x.owner(), address(0));
        vm.expectRevert(PactolusVaultCLBase.NotOwner.selector); x.queue(PactolusVaultCLBase.Change.Keeper, abi.encode(bob));
        vm.expectRevert(PactolusVaultCLBase.NotOwner.selector); x.execute(PactolusVaultCLBase.Change.Keeper, abi.encode(bob));
        vm.expectRevert(PactolusVaultCLBase.NotKeeper.selector); x.claimRewards(0, 0, 60);
        vm.expectRevert(PactolusVaultCLBase.Locked.selector); x.withdrawOne(1, true, 0, bob, false);
        vm.expectRevert(PactolusVaultCLBase.Locked.selector); x.claimHeld(true, bob, false);
        vm.prank(address(0)); vm.expectRevert(PactolusVaultCLBase.NotReady.selector); x.acceptOwnership();
        PactolusMathCL other = new PactolusMathCL();
        vm.expectRevert(PactolusVaultCLBase.BadConfig.selector); new PactolusVaultCL(other, address(x));
        (bool ok,) = address(v).call(abi.encodeWithSignature("nothingLikeThis()")); assertFalse(ok);
    }
}
contract Other {
    address public vault; address public token; address public out;
    constructor(address a, address b, address c) { (vault, token, out) = (a, b, c); }
}
contract OtherGauge { address public constant pool = 0x37A8FC0ff1De124CA3522F7392C9E5eA725c9079; }
/// a seller that later says it belongs to somebody else
contract Turns { address public vault; address public constant token = 0x2ea9E66Adb86b0Ed71f79ab2e81a31147eDc3215; constructor(address v) { vault = v; } function turn() external { vault = address(1); } }
/// answers everything the way the real one does
contract Double {
    address immutable real; constructor(PactolusRewardSeller s) { real = address(s); }
    fallback() external { (, bytes memory r) = real.staticcall(msg.data); assembly { return(add(r, 32), mload(r)) } }
}
