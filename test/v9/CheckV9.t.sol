// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OpenVaultV9, IFactoryOpen, IVaultOpen} from "../../script/OpenVaultV9.s.sol";
import {Test} from "forge-std/Test.sol";
import {PactolusVaultV9, PactolusVaultV9Module, PactolusVaultV9Base} from "../../src/PactolusVaultV9.sol";
import {PactolusFactoryV9} from "../../src/PactolusFactoryV9.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {PactolusCheckV9} from "../../src/PactolusCheckV9.sol";
import {PoolKey, IPoolManager, IStateView} from "../../src/interfaces/IUniswapV4.sol";
import {Att} from "../PactolusVaultV3Fork.t.sol";
import {OpenCheck} from "./OpenCheck.sol";

interface IPMz is IPoolManager { function initialize(PoolKey memory, uint160) external returns (int24); }
interface IERC20z { function approve(address, uint256) external returns (bool); function balanceOf(address) external view returns (uint256); function transfer(address, uint256) external returns (bool); }

contract Inner { bool public no; error Never(); function set(bool x) external { no = x; } function check(uint160) external view returns (uint160) { if (no) revert Never(); return 7; } }

contract Broken {
    uint256 immutable how;
    constructor(uint256 h) { how = h; }
    fallback() external {
        if (how == 0) return;
        if (how == 1) assembly { return(0, 31) }
        if (how == 2) assembly { return(0, 64) }
        if (how == 3) assembly { invalid() }
        if (how == 4) assembly { revert(0, 200000) }
        assembly { return(0, 32) }
    }
}

/// The second key's price check: what waits for it, what does not, and who may do what.
contract CheckV9Test is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;

    PactolusFactoryV9 factory; PactolusVaultV9 vault; PactolusVaultV9 other; PactolusVaultV9Module m; PactolusCheckV9 chk;
    PoolKey key; Att trader; uint160 mkt;
    address owner = makeAddr("owner"); address keeper = makeAddr("keeper"); address second = makeAddr("second");
    address alice = makeAddr("alice"); address bob = makeAddr("bob");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        chk = new PactolusCheckV9(owner, second, address(0), 1 days, 15 minutes, 100);
        factory = _factory(address(chk));
        key = PoolKey(USDC, KNTQ, 2500, 50, address(0));
        mkt = uint160(uint256(7e6) * 2 ** 96); // any price does: the pool is new
        IPMz(address(PM)).initialize(key, mkt);
        vault = PactolusVaultV9(payable(factory.createVault(key, 1200)));
        other = PactolusVaultV9(payable(factory.createVault(key, 2400)));
        m = PactolusVaultV9Module(address(vault));
        trader = new Att(PM, SV, key);
        address[3] memory us = [alice, bob, address(trader)];
        for (uint256 i; i < 3; i++) {
            deal(USDC, us[i], 10_000_000e6);
            deal(KNTQ, us[i], 10_000_000_000e18);
            vm.startPrank(us[i]);
            IERC20z(USDC).approve(address(vault), type(uint256).max);
            IERC20z(KNTQ).approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
        _name(address(vault), true);
        _mark(mkt);
        vm.prank(alice);
        vault.deposit(5_000e6, 1_000_000e18, 0, alice);
    }

    // ---------------------------------------------------------------- helpers
    function _factory(address c) internal returns (PactolusFactoryV9) {
        return new PactolusFactoryV9(PM, SV, address(new PactolusVaultV9(address(new PactolusVaultV9Module()))), address(new PactolusMathV9(30)),
            owner, keeper, makeAddr("treasury"), 1000, 2500, type(uint256).max, 1 days, new address[](0), c);
    }
    function _one(address v, uint160 p) internal pure returns (address[] memory a, uint160[] memory q) { a = new address[](1); q = new uint160[](1); (a[0], q[0]) = (v, p); }
    /// the admin says that the second key has a price from outside this vault's pool
    function _name(address v, bool on) internal { address[] memory a = new address[](1); a[0] = v; vm.prank(owner); chk.setOutsidePrice(a, on); }
    function _markAt(address v, uint160 p, uint256 at) internal { (address[] memory a, uint160[] memory q) = _one(v, p); vm.prank(second); chk.post(a, q, uint64(at)); }
    function _mark(uint160 p) internal { _markAt(address(vault), p, vm.getBlockTimestamp()); }
    function _post(uint160 p) internal { vm.prank(keeper); vault.postReferencePrice(p); }
    function _wait(uint256 s) internal { vm.warp(vm.getBlockTimestamp() + s); }
    /// a price `bps` away from p (in price)
    function _off(uint160 p, int256 bps) internal pure returns (uint160) { return uint160(uint256(p) * _root(uint256(10_000 + bps) * 1e14) / 1e9); }
    function _root(uint256 x) internal pure returns (uint256 z) { z = x; uint256 y = x / 2 + 1; while (y < z) { z = y; y = (x / y + y) / 2; } }
    function _slow() internal view returns (uint160, uint160, uint160) { return (vault.anchorSqrtPriceX96(), vault.recentLowSqrtPriceX96(), vault.recentHighSqrtPriceX96()); }

    /// the reference goes to `to`; the pool is next to it for each step only, and at `back` in between
    function _walk(uint160 to, uint160 back) internal {
        while (vault.refSqrtPriceX96() != to) {
            uint256 r = vault.refSqrtPriceX96();
            uint160 x = to > r ? (r * 10_024 / 10_000 > to ? to : uint160(r * 10_024 / 10_000)) : (r * 9_976 / 10_000 < to ? to : uint160(r * 9_976 / 10_000));
            _wait(61);
            trader.swapTo(x);
            _post(x);
            trader.swapTo(back);
        }
    }

    /// every action that needs a price, refused for the same reason
    function _refused(bytes4 why) internal {
        (uint160 p,) = vault.sqrtPrice();
        (bool ok, bytes4 w) = chk.passes(address(vault), p);
        assertFalse(ok);
        assertEq(w, why, "the app sees why");
        vm.startPrank(keeper);
        vm.expectRevert(why); vault.redeploy();
        vm.expectRevert(why); vault.rebalance();
        vm.stopPrank();
        vm.expectRevert(why); vault.compound();
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        vm.startPrank(bob);
        vm.expectRevert(why); vault.deposit(t0 / 10, t1 / 10, 0, bob);
        vm.expectRevert(why); vault.deposit(0, t1 / 100, 0, bob);
        vm.stopPrank();
    }

    function _works() internal {
        uint256 id = vm.snapshotState();
        (uint160 p,) = vault.sqrtPrice();
        (bool ok, bytes4 w) = chk.passes(address(vault), p);
        assertTrue(ok && w == bytes4(0));
        vault.compound();
        vm.prank(keeper); vault.redeploy();
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        vm.prank(bob); vault.deposit(t0 / 10, t1 / 10, 0, bob);
        vm.revertToState(id);
    }

    // ---------------------------------------------------------------- what waits for the second key
    function test_nothingBeforeItsFirstPrice() public {
        _name(address(other), true);
        vm.startPrank(alice);
        IERC20z(USDC).approve(address(other), type(uint256).max);
        IERC20z(KNTQ).approve(address(other), type(uint256).max);
        vm.expectRevert(PactolusCheckV9.NoFreshPrice.selector); // a price for another vault of the same pool is none
        other.deposit(5_000e6, 1_000_000e18, 0, alice);
        vm.stopPrank();
        _markAt(address(other), mkt, vm.getBlockTimestamp());
        vm.prank(alice);
        other.deposit(5_000e6, 1_000_000e18, 0, alice);
    }

    function test_aPriceCountsFifteenMinutesFromWhenItWasRead() public {
        _wait(10 minutes);
        _post(mkt);
        uint256 read = vm.getBlockTimestamp() - 5 minutes;
        _markAt(address(vault), mkt, read); // it arrives five minutes late
        vm.warp(read + 15 minutes);
        _works();
        vm.warp(read + 15 minutes + 1);
        _refused(PactolusCheckV9.NoFreshPrice.selector);
        // a later price is never replaced by an earlier one, and none comes from the future
        _mark(mkt);
        (uint160 p, uint64 at) = chk.marks(address(vault));
        _markAt(address(vault), mkt / 2, vm.getBlockTimestamp() - 1);
        _markAt(address(vault), mkt / 2, vm.getBlockTimestamp());
        (uint160 p2, uint64 at2) = chk.marks(address(vault));
        assertTrue(p == p2 && at == at2);
        (address[] memory a, uint160[] memory q) = _one(address(vault), mkt);
        vm.startPrank(second);
        vm.expectRevert(PactolusCheckV9.BadConfig.selector);
        chk.post(a, q, uint64(vm.getBlockTimestamp() + 1));
        vm.expectRevert(PactolusCheckV9.BadConfig.selector);
        chk.post(a, new uint160[](2), uint64(vm.getBlockTimestamp()));
        vm.stopPrank();
    }

    function test_thePoolMustBeWithinOnePercent() public {
        _wait(601);
        _mark(mkt);
        int256[4] memory d = [int256(99), -99, 102, -102];
        for (uint256 i; i < 4; i++) {
            uint256 id = vm.snapshotState();
            trader.swapTo(_off(mkt, d[i]));
            _post(mkt);
            if (i < 2) _works(); else _refused(PactolusCheckV9.CheckDisagrees.selector);
            vm.revertToState(id);
        }
    }

    /// the keeper's reference goes wherever it likes, the pool is pushed next to it: nothing is done there, and the slow prices stay
    function test_theReferenceAloneIsNotEnough() public {
        for (uint256 side; side < 2; side++) {
            uint256 id = vm.snapshotState();
            uint160 far = _off(mkt, side == 0 ? int256(300) : int256(-300));
            _mark(mkt);
            _walk(far, mkt);
            (uint160 a, uint160 l, uint160 h) = _slow();
            assertLe(side == 0 ? uint256(h) * 1e6 / mkt : uint256(mkt) * 1e6 / l, 1_005_100, "at most the check's 1%");
            for (uint256 i; i < 150; i++) { // a day, pushed for every post
                _wait(10 minutes);
                _mark(mkt);
                trader.swapTo(far);
                _post(far);
                if (i == 149) _refused(PactolusCheckV9.CheckDisagrees.selector);
                trader.swapTo(mkt);
            }
            (uint160 a2, uint160 l2, uint160 h2) = _slow();
            assertTrue(a2 == a && l2 == l && h2 == h, "they stay");
            // both keys at the market again: work goes on
            _walk(mkt, mkt);
            _mark(mkt);
            _works();
            vm.revertToState(id);
        }
    }

    /// the slow prices go on when both keys agree, and what they missed is not made up for
    function test_slowPricesFollowWhenBothAgree() public {
        uint160 to = _off(mkt, 200);
        _mark(mkt);
        _walk(to, to); // the market moves, the second key does not say so yet
        uint160 a = vault.anchorSqrtPriceX96();
        _wait(1 days);
        _post(to);
        assertEq(vault.anchorSqrtPriceX96(), a, "silent for a day");
        _wait(2 minutes);
        _mark(to);
        _post(to);
        uint160 b = vault.anchorSqrtPriceX96();
        assertGt(b, a);
        assertLe(uint256(b - a) * 1e9 / a, uint256(500) * 1e5 * 120 / 1 days / 2 + 2, "two minutes, not a day");
        assertEq(vault.recentHighSqrtPriceX96(), to);
        // and when the keeper posted nothing for a day, its next reference counts for 15 minutes
        _wait(1 days);
        _mark(to);
        _post(to);
        assertLe(uint256(vault.anchorSqrtPriceX96() - b) * 1e9 / b, uint256(500) * 1e5 * 900 / 1 days / 2 + 2);
    }

    function test_oneTokenDepositsArePricedAtTheWorstOfBothKeys() public {
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        for (uint256 side; side < 2; side++) {
            (uint256 d0, uint256 d1) = side == 0 ? (t0 / 50, uint256(0)) : (uint256(0), t1 / 50);
            uint256[3] memory s;
            for (uint256 i; i < 3; i++) { // the second key at the market, below, above
                uint256 id = vm.snapshotState();
                _wait(1);
                _mark(i == 0 ? mkt : _off(mkt, i == 1 ? int256(-90) : int256(90)));
                vm.prank(bob);
                (s[i],,) = vault.deposit(d0, d1, 0, bob);
                vm.revertToState(id);
            }
            uint256 worse = side == 0 ? s[1] : s[2];
            assertEq(side == 0 ? s[2] : s[1], s[0], "never better than at the pool's price");
            assertLt(worse, s[0] * 9_965 / 10_000);
            assertGt(worse, s[0] * 9_935 / 10_000); // half of the 0.9%: the vault holds the token as well
        }
    }

    // ---------------------------------------------------------------- what never waits
    function test_withdrawalsIncomeAndReferencesNeedNoneOfThis() public {
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        vm.prank(bob);
        vault.deposit(t0 / 5, t1 / 5, 0, bob);
        vm.prank(bob);
        m.setIncomeMode(true);
        trader.swapTo(_off(mkt, 50));
        trader.swapTo(mkt);
        vm.prank(owner);
        chk.removeSigner();
        _wait(2 days);
        _post(mkt);
        _refused(PactolusCheckV9.NoFreshPrice.selector);
        vm.prank(bob);
        (uint256 i0, uint256 i1) = m.claimIncome(bob, 0, 0);
        assertGt(i0 + i1, 0, "income");
        vault.claimFees();
        // even a check that fails in every way
        vm.etch(address(chk), hex"fe");
        trader.swapTo(_off(mkt, 2_000));
        _wait(61);
        _post(_off(mkt, 40));
        (t0, t1) = vault.getTotalAmounts();
        uint256 s = vault.balanceOf(bob);
        uint256 supply = vault.totalSupply();
        vm.prank(bob);
        (uint256 o0, uint256 o1) = vault.withdraw(s, 0, 0, bob);
        assertApproxEqAbs(o0, t0 * s / supply, 1e3);
        assertApproxEqRel(o1, t1 * s / supply, 1e12);
        s = vault.balanceOf(alice);
        vm.prank(alice);
        vault.withdraw(s, 0, 0, alice);
        assertEq(vault.totalSupply(), 1_000_000);
    }

    // ---------------------------------------------------------------- who may do what
    function test_onlyTheSecondKeyPosts() public {
        (address[] memory a, uint160[] memory q) = _one(address(vault), mkt);
        address[4] memory no = [owner, keeper, alice, address(vault)];
        for (uint256 i; i < 4; i++) { vm.prank(no[i]); vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.post(a, q, uint64(vm.getBlockTimestamp())); }
        vm.startPrank(second);
        vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.proposeSigner(alice);
        vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.applySigner();
        vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.cancelSigner();
        vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.removeSigner();
        vm.stopPrank();
    }

    /// two keys that read one pool are one source: without a price from outside nothing starts and nothing follows, for as long
    /// as the pool is moved, and everybody can leave
    function test_aVaultWithoutAnOutsidePriceWaits() public {
        _wait(61);
        _post(mkt);
        _mark(mkt);
        _works();
        _name(address(vault), false);
        _refused(PactolusCheckV9.NoOutsidePrice.selector);
        (uint160 a, uint160 l, uint160 h) = _slow();
        uint160 p = mkt;
        for (uint256 i; i < 60; i++) { // both keys follow the pool
            p = _off(p, 45);
            _wait(10 minutes);
            trader.swapTo(p);
            _mark(p);
            _post(p);
        }
        _refused(PactolusCheckV9.NoOutsidePrice.selector);
        (uint160 a2, uint160 l2, uint160 h2) = _slow();
        assertTrue(a2 == a && l2 == l && h2 == h, "the slow prices stay");
        uint256 all = vault.balanceOf(alice);
        vm.prank(alice);
        vault.withdraw(all, 0, 0, alice);
        assertEq(vault.totalSupply(), 1_000_000, "withdrawals are open");
    }

    function test_onlyTheAdminNamesVaults() public {
        address[] memory a = new address[](1);
        a[0] = address(other);
        address[4] memory no = [second, keeper, alice, address(other)];
        for (uint256 i; i < 4; i++) { vm.prank(no[i]); vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.setOutsidePrice(a, true); }
        _markAt(address(other), mkt, vm.getBlockTimestamp());
        vm.expectRevert(PactolusCheckV9.NoOutsidePrice.selector); chk.checkFor(address(other), mkt); // the next vault starts without
        _name(address(other), true);
        assertEq(chk.checkFor(address(other), mkt), mkt);
    }

    function test_oneKeyInBothRolesGetsNoYes() public {
        vm.prank(owner); m.proposeKeeper(second);
        _wait(1 days + 1);
        vm.prank(owner); m.applyKeeper();
        keeper = second;
        _post(mkt);
        _mark(mkt);
        _refused(PactolusCheckV9.OneKeyForBoth.selector);
    }

    function test_anotherSecondKey() public {
        address next = makeAddr("next");
        vm.startPrank(owner);
        vm.expectRevert(PactolusCheckV9.NotReady.selector); chk.applySigner();
        vm.expectRevert(PactolusCheckV9.BadConfig.selector); chk.proposeSigner(owner);
        vm.expectRevert(PactolusCheckV9.BadConfig.selector); chk.proposeSigner(address(0));
        chk.proposeSigner(next);
        chk.cancelSigner();
        _wait(1 days + 1);
        vm.expectRevert(PactolusCheckV9.NotReady.selector); chk.applySigner();
        chk.proposeSigner(next);
        vm.stopPrank();
        _post(mkt);
        _mark(mkt);
        _works();
        vm.prank(owner);
        chk.removeSigner(); // at once, and its last price goes with it
        _refused(PactolusCheckV9.NoFreshPrice.selector);
        _wait(1 days - 1);
        vm.prank(owner);
        vm.expectRevert(PactolusCheckV9.NotReady.selector); chk.applySigner();
        _wait(1);
        vm.prank(owner);
        chk.applySigner();
        assertEq(chk.signer(), next);
        second = next;
        _post(mkt);
        _markAt(address(vault), mkt, vm.getBlockTimestamp() - 1); // read before it was the second key
        _refused(PactolusCheckV9.NoFreshPrice.selector);
        _mark(mkt);
        _works();
    }

    /// a key that is replaced without being removed first: its prices end with it
    function test_pricesOfAnEarlierKeyDoNotCount() public {
        vm.prank(owner); chk.proposeSigner(bob);
        _wait(1 days + 1);
        _post(mkt);
        _mark(mkt);
        _works();
        _wait(1);
        vm.prank(owner); chk.applySigner();
        _refused(PactolusCheckV9.NoFreshPrice.selector);
    }

    /// both keys at work in the second of the change, whichever comes first in it
    function test_aPriceBelongsToTheKeyThatPostedIt() public {
        vm.prank(owner); chk.proposeSigner(bob);
        _wait(1 days);
        _post(mkt);
        _mark(_off(mkt, 90));
        _works();
        vm.prank(owner); chk.applySigner(); // the same second
        _refused(PactolusCheckV9.NoFreshPrice.selector);
        second = bob;
        _mark(mkt); // and the new key does not have to wait for the next one
        _works();
        assertEq(chk.checkFor(address(vault), mkt), mkt);
        _mark(_off(mkt, 90));
        assertEq(chk.checkFor(address(vault), mkt), mkt, "one price a second from one key");
    }

    function test_aQueuedKeyExpires() public {
        vm.prank(owner); chk.proposeSigner(bob);
        uint256 id = vm.snapshotState();
        _wait(1 days + 3 days);
        vm.prank(owner); chk.applySigner();
        assertEq(chk.signer(), bob);
        vm.revertToState(id);
        _wait(1 days + 3 days + 1);
        vm.startPrank(owner);
        vm.expectRevert(PactolusCheckV9.NotReady.selector); chk.applySigner();
        chk.removeSigner();
        vm.expectRevert(PactolusCheckV9.NotReady.selector); chk.applySigner();
        chk.proposeSigner(bob);
        _wait(1 days);
        chk.applySigner();
        vm.stopPrank();
    }

    function test_theAdminHandsOver() public {
        address next = makeAddr("next");
        address[3] memory no = [alice, second, keeper];
        for (uint256 i; i < 3; i++) {
            vm.startPrank(no[i]);
            vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.transferAdmin(no[i]);
            vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.cancelAdmin();
            vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.acceptAdmin();
            vm.stopPrank();
        }
        vm.prank(address(0)); vm.expectRevert(PactolusCheckV9.NotReady.selector); chk.acceptAdmin();
        vm.startPrank(owner);
        vm.expectRevert(PactolusCheckV9.BadConfig.selector); chk.transferAdmin(address(0));
        vm.expectRevert(PactolusCheckV9.BadConfig.selector); chk.transferAdmin(second);
        chk.proposeSigner(bob);
        vm.expectRevert(PactolusCheckV9.BadConfig.selector); chk.transferAdmin(bob);
        chk.cancelSigner();
        chk.transferAdmin(next);
        vm.expectRevert(PactolusCheckV9.BadConfig.selector); chk.proposeSigner(next);
        chk.cancelAdmin();
        vm.stopPrank();
        _wait(1 days);
        vm.prank(next); vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.acceptAdmin();
        vm.prank(owner); chk.transferAdmin(next);
        _wait(1 days - 1);
        vm.prank(next); vm.expectRevert(PactolusCheckV9.NotReady.selector); chk.acceptAdmin();
        uint256 id = vm.snapshotState();
        _wait(3 days + 2);
        vm.prank(next); vm.expectRevert(PactolusCheckV9.NotReady.selector); chk.acceptAdmin();
        vm.revertToState(id);
        _wait(1);
        vm.prank(owner); vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.acceptAdmin();
        vm.prank(next); chk.acceptAdmin();
        assertEq(chk.admin(), next);
        assertEq(chk.pendingAdmin(), address(0));
        assertEq(chk.adminReadyAt(), 0);

        // everything is the new one's, nothing is left with the old one
        vm.startPrank(owner);
        address[] memory a = new address[](1);
        vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.removeSigner();
        vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.proposeSigner(bob);
        vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.setOutsidePrice(a, true);
        vm.expectRevert(PactolusCheckV9.NotAllowed.selector); chk.transferAdmin(owner);
        vm.stopPrank();
        _post(mkt);
        _mark(mkt);
        _works();
        vm.startPrank(next);
        chk.proposeSigner(bob);
        chk.removeSigner();
        vm.stopPrank();
        _refused(PactolusCheckV9.NoFreshPrice.selector);
        _wait(1 days);
        vm.prank(next); chk.applySigner();
        second = bob;
        _post(mkt);
        _mark(mkt);
        _works();
    }

    function test_theCheckBehindMustAgreeToo() public {
        Inner inner = new Inner();
        PactolusCheckV9 c = new PactolusCheckV9(owner, second, address(inner), 1 days, 15 minutes, 100);
        vm.prank(owner); m.proposeOracle(address(c));
        _wait(1 days + 1);
        vm.prank(owner); m.applyOracle();
        _post(mkt);
        chk = c;
        _name(address(vault), true); // each check has a list of its own
        _mark(mkt);
        _works();
        assertEq(c.checkFor(address(vault), mkt), mkt);
        inner.set(true);
        _refused(Inner.Never.selector);
    }

    /// a check that answers nothing, too much, never or without end holds nothing up but deposits, moves and the slow prices
    function test_aBrokenCheckIsANo() public {
        for (uint256 i; i < 6; i++) {
            uint256 s = vm.snapshotState();
            address c = address(new Broken(i));
            vm.prank(owner); m.proposeOracle(c);
            _wait(1 days + 1);
            vm.prank(owner); m.applyOracle();
            vm.prank(alice); m.setIncomeMode(true);
            (uint160 a, uint160 l, uint160 h) = _slow();
            trader.swapTo(_off(mkt, 40));
            _wait(60);
            vm.prank(keeper); vault.postReferencePrice{gas: 3_000_000}(_off(mkt, 30));
            assertEq(vault.refUpdatedAt(), vm.getBlockTimestamp());
            (uint160 a2, uint160 l2, uint160 h2) = _slow();
            if (i == 5) assertTrue(a2 != a || h2 != h, "a yes with 32 bytes counts");
            else assertTrue(a2 == a && l2 == l && h2 == h);
            vm.prank(alice); m.claimIncome(alice, 0, 0);
            uint256 all = vault.balanceOf(alice);
            vm.prank(alice); vault.withdraw(all, 0, 0, alice);
            vm.revertToState(s);
        }
    }

    function test_settings() public {
        vm.expectRevert(PactolusCheckV9.BadConfig.selector); new PactolusCheckV9(owner, owner, address(0), 1 days, 900, 100);
        vm.expectRevert(PactolusCheckV9.BadConfig.selector); new PactolusCheckV9(address(0), second, address(0), 1 days, 900, 100);
        vm.expectRevert(PactolusCheckV9.BadConfig.selector); new PactolusCheckV9(owner, address(0), address(0), 1 days, 900, 100);
        vm.expectRevert(PactolusCheckV9.BadConfig.selector); new PactolusCheckV9(owner, second, alice, 1 days, 900, 100);
        vm.expectRevert(PactolusCheckV9.BadConfig.selector); new PactolusCheckV9(owner, second, address(0), 1 hours - 1, 900, 100);
        vm.expectRevert(PactolusCheckV9.BadConfig.selector); new PactolusCheckV9(owner, second, address(0), 1 days, 3601, 100);
        vm.expectRevert(PactolusCheckV9.BadConfig.selector); new PactolusCheckV9(owner, second, address(0), 1 days, 900, 501);
    }

    // ---------------------------------------------------------------- factory
    function test_everyVaultHasACheck() public {
        PactolusVaultV9 impl = new PactolusVaultV9(address(new PactolusVaultV9Module()));
        address math = address(new PactolusMathV9(30));
        vm.expectRevert(PactolusFactoryV9.BadConfig.selector);
        new PactolusFactoryV9(PM, SV, address(impl), math, owner, keeper, address(0xFEE), 1000, 2500, 0, 1 days, new address[](0), address(0));
        PactolusFactoryV9 f = _factory(address(chk));
        address a = address(new OpenCheck());
        vm.startPrank(owner);
        f.proposeOracle(USDC, KNTQ, a);
        vm.stopPrank();
        vm.prank(alice); f.createVault(key, 600); // somebody else's vault holds nothing up
        vm.startPrank(owner);
        f.applyOracle();                       // before the first official vault: at once
        address first = f.createOfficial(key, 1200);
        assertEq(PactolusVaultV9(payable(first)).oracle(), a);
        assertTrue(f.official(first));
        f.proposeOracle(USDC, KNTQ, address(0));
        vm.expectRevert(PactolusFactoryV9.NotReady.selector);
        f.applyOracle();                       // from then on: behind the timelock
        _wait(1 days + 1);
        f.applyOracle();
        assertEq(PactolusVaultV9(payable(f.createVault(key, 2400))).oracle(), address(chk), "never without one");
        vm.stopPrank();
    }

    function test_aCheckIsReplacedNeverRemoved() public {
        vm.startPrank(owner);
        vm.expectRevert(PactolusVaultV9Base.BadConfig.selector); m.proposeOracle(address(0));
        vm.expectRevert(PactolusVaultV9Base.BadConfig.selector); m.proposeOracle(alice);
        vm.stopPrank();
    }

    /// a vault opens closed; OpenVaultV9 lets deposits in only when it is the one that was meant and both keys agree
    function test_openingAVault() public {
        OpenVaultV9 s = new OpenVaultV9();
        PactolusFactoryV9 f = new PactolusFactoryV9(PM, SV, address(new PactolusVaultV9(address(new PactolusVaultV9Module()))), address(new PactolusMathV9(30)),
            owner, keeper, makeAddr("treasury"), 1000, 2500, 0, 1 days, new address[](0), address(chk));
        OpenVaultV9.Want memory w = OpenVaultV9.Want(key, 1200, owner, keeper, second);
        IFactoryOpen o = IFactoryOpen(address(f));
        vm.expectRevert(bytes("no official vault for this pool and width")); s.checkOpen(o, w);
        // before the first official vault a pair's check needs no wait, whatever others have opened
        address first = address(new PactolusCheckV9(owner, second, address(0), 1 days, 15 minutes, 100));
        vm.prank(bob); f.createVault(key, 1800);
        vm.startPrank(owner);
        f.proposeOracle(USDC, KNTQ, first); f.applyOracle(); assertEq(f.oracleFor(USDC, KNTQ), first);
        f.proposeOracle(USDC, KNTQ, address(0)); f.applyOracle();
        vm.stopPrank();
        // somebody else's vaults come first: the same pool and width, and the same pair with another fee
        PoolKey memory dear = PoolKey(USDC, KNTQ, 50_000, 1000, address(0));
        IPMz(address(PM)).initialize(dear, mkt);
        vm.startPrank(alice);
        address strangers = f.createVault(key, 1200); f.createVault(dear, 4000);
        vm.expectRevert(PactolusFactoryV9.NotOwner.selector); f.createOfficial(key, 2400);
        vm.stopPrank();
        vm.expectRevert(bytes("no official vault for this pool and width")); s.checkOpen(o, w);
        vm.prank(owner); vault = PactolusVaultV9(payable(f.createOfficial(key, 1200)));
        assertTrue(f.official(address(vault)) && !f.official(strangers) && f.creatorOf(address(vault)) == owner);
        vm.expectRevert(bytes("its price check has no outside price for it")); s.checkOpen(o, w);
        _name(address(vault), true);
        vm.expectRevert(bytes("a price is missing or the pool is away from it: is keeper/prices.js running?")); s.checkOpen(o, w);
        _mark(mkt);
        assertEq(s.checkOpen(o, w), address(vault));
        vm.startPrank(alice);
        IERC20z(USDC).approve(address(vault), type(uint256).max);
        IERC20z(KNTQ).approve(address(vault), type(uint256).max);
        vm.expectRevert(PactolusVaultV9Base.CapExceeded.selector); vault.deposit(5_000e6, 1_000_000e18, 0, alice);
        vm.expectRevert(PactolusVaultV9Base.NotOwner.selector); PactolusVaultV9Module(address(vault)).setCap(1e30);
        vm.stopPrank();
        // anything else than what was asked for
        w.width = 2400; vm.expectRevert(bytes("no official vault for this pool and width")); s.checkOpen(o, w); w.width = 1200;
        w.key.fee = 3000; vm.expectRevert(bytes("no official vault for this pool and width")); s.checkOpen(o, w); w.key.fee = 2500;
        w.keeper = alice; vm.expectRevert(bytes("another keeper")); s.checkOpen(o, w); w.keeper = keeper;
        w.signer = alice; vm.expectRevert(bytes("no second key")); s.checkOpen(o, w); w.signer = second;
        w.owner = alice; vm.expectRevert(bytes("not made by or not owned by the owner")); s.checkOpen(o, w); w.owner = owner;
        assertEq(s.checkOpen(o, w), address(vault));
        // each of its slow prices counts
        bytes4[4] memory slow = [vault.refSqrtPriceX96.selector, vault.anchorSqrtPriceX96.selector,
            vault.recentLowSqrtPriceX96.selector, vault.recentHighSqrtPriceX96.selector];
        for (uint256 i; i < 4; i++) {
            vm.mockCall(address(vault), abi.encodeWithSelector(slow[i]), abi.encode(_off(mkt, 300)));
            vm.expectRevert(bytes("the vault started far from today's price: wait until its slow prices have followed, or make another"));
            s.checkOpen(o, w);
            vm.clearMockedCalls();
        }
        assertEq(s.checkOpen(o, w), address(vault));
        // a stranger's vault that was made official by hand is still not the owner's
        vm.prank(alice); address late = f.createVault(key, 600);
        vm.prank(owner); f.setOfficial(late, true);
        w.width = 600; vm.expectRevert(bytes("not made by or not owned by the owner")); s.checkOpen(o, w); w.width = 1200;
        // the pair has got a check of its own since
        address own = address(new PactolusCheckV9(owner, second, address(0), 1 days, 15 minutes, 100));
        vm.prank(owner); f.proposeOracle(USDC, KNTQ, own);
        _wait(1 days + 1);
        vm.prank(owner); f.applyOracle();
        vm.expectRevert(bytes("another price check")); s.checkOpen(o, w);
        vm.prank(owner); f.proposeOracle(USDC, KNTQ, address(0));
        _wait(1 days + 1);
        vm.prank(owner); f.applyOracle();
        vm.expectRevert(bytes("a price is missing or the pool is away from it: is keeper/prices.js running?")); s.checkOpen(o, w);
        _mark(mkt); s.checkOpen(o, w);
        vm.prank(owner); chk.removeSigner();
        vm.expectRevert(bytes("no second key")); s.checkOpen(o, w);
        assertTrue(s.listed(address(0)) && s.listed(USDC) && s.listed(KNTQ) && !s.listed(address(trader)));
    }

    /// the cap counts shares: it follows a first deposit that stays, and what a share is worth by then
    function test_openingInSteps() public {
        OpenVaultV9 s = new OpenVaultV9();
        PactolusFactoryV9 f = new PactolusFactoryV9(PM, SV, factory.implementation(), factory.pricer(), owner, keeper, makeAddr("treasury"),
            1000, 2500, 0, 1 days, new address[](0), address(chk));
        vm.prank(owner); vault = PactolusVaultV9(payable(f.createOfficial(key, 1200)));
        IVaultOpen v = IVaultOpen(address(vault));
        _name(address(vault), true);
        _mark(mkt);
        vm.expectRevert(bytes("the first deposit comes before the cap for everybody: DOLLARS is too much for it")); s.firstCap(v, 2_001);
        (uint256 cap, uint256 in0, uint256 in1) = s.firstCap(v, 1_000);
        assertApproxEqAbs(s.usd(v, in0, in1), 1_000e6, 10);
        vm.prank(owner); PactolusVaultV9Module(address(vault)).setCap(cap);
        assertApproxEqAbs(s.allows(address(vault)), 1_100, 1);
        for (uint256 i; i < 2; i++) {
            vm.startPrank(i == 0 ? alice : bob);
            IERC20z(USDC).approve(address(vault), type(uint256).max);
            IERC20z(KNTQ).approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
        vm.prank(alice); vault.deposit(in0, in1, 0, alice);
        vm.prank(bob); vm.expectRevert(PactolusVaultV9Base.CapExceeded.selector); vault.deposit(in0 / 5, in1 / 5, 0, bob);
        s.checkFirst(v, alice);
        vm.expectRevert(bytes("FIRST does not hold the first deposit: somebody else came first")); s.checkFirst(v, bob);
        // tokens given to the vault raise what a share is worth: the next cap has fewer of them
        cap = s.capFor(v, 25_000);
        vm.prank(bob); IERC20z(USDC).transfer(address(vault), 1_000e6);
        assertApproxEqRel(s.capFor(v, 25_000), cap / 2, 0.01e18);
        vm.expectRevert(bytes("the vault holds too little for this cap: add to the first deposit, or raise it in steps")); s.capFor(v, 101_000);
        cap = s.capFor(v, 25_000);
        vm.prank(owner); PactolusVaultV9Module(address(vault)).setCap(cap);
        assertApproxEqAbs(s.allows(address(vault)), 25_000, 1);
    }

    /// what the script refuses about a pool
    function test_openingAsksForTheRightPool() public {
        OpenVaultV9 s = new OpenVaultV9();
        PoolKey memory k = PoolKey(USDC, KNTQ, 3000, 60, address(0));
        s.checkPool(k, 0, 100, 100);
        k.fee = 8000; s.checkPool(k, 0, 100, 100);
        k.fee = 8001; vm.expectRevert(bytes("the pool's fee is too near the band of the price check")); s.checkPool(k, 0, 100, 100);
        s.checkPool(k, 0, 200, 100);
        vm.expectRevert(bytes("a deposit of one token would cost less than a trade in this pool")); s.checkPool(k, 0, 200, 80);
        k.fee = 3000; s.checkPool(k, 0, 100, 30);
        vm.expectRevert(bytes("the pool's fee is too near the band of the price check")); s.checkPool(k, 20_000, 100, 100); // a hook on top
        k.fee = 0x800000; vm.expectRevert(bytes("the hook sets the fee: pass the most a trade pays as HOOK_FEE")); s.checkPool(k, 0, 100, 100);
        vm.expectRevert(bytes("the pool's fee is too near the band of the price check")); s.checkPool(k, 10_000, 100, 100);
        s.checkPool(k, 3_000, 100, 100);
        vm.mockCall(KNTQ, abi.encodeWithSignature("totalSupply()"), abi.encode(uint256(1) << 127));
        vm.expectRevert(bytes("a token with too large a supply")); s.checkPool(k, 3_000, 100, 100);
        vm.mockCall(KNTQ, abi.encodeWithSignature("totalSupply()"), abi.encode((uint256(1) << 127) - 1));
        s.checkPool(k, 3_000, 100, 100);
        k.currency1 = address(trader); vm.expectRevert(bytes("a token without an outside price")); s.checkPool(k, 3_000, 100, 100);
    }

    /// the pool was pushed while the vault was made, and is back: its slow price is not a real one
    function test_openingRefusesAPushedStart() public {
        OpenVaultV9 s = new OpenVaultV9();
        PactolusFactoryV9 f = _factory(address(chk));
        PoolKey memory k = PoolKey(USDC, KNTQ, 3100, 50, address(0));
        IPMz(address(PM)).initialize(k, _off(mkt, 1500));
        vm.prank(owner); vault = PactolusVaultV9(payable(f.createOfficial(k, 1200)));
        new Att(PM, SV, k).swapTo(mkt); // nothing is in the pool: one step
        (uint160 p,) = vault.sqrtPrice();
        assertEq(p, mkt);
        _name(address(vault), true);
        _mark(mkt);
        vm.expectRevert(bytes("the vault started far from today's price: wait until its slow prices have followed, or make another"));
        s.checkOpen(IFactoryOpen(address(f)), OpenVaultV9.Want(k, 1200, owner, keeper, second));
        assertTrue(s.near(_off(mkt, 149), mkt, 150) && !s.near(_off(mkt, 152), mkt, 150) && !s.near(_off(mkt, -152), mkt, 150));
    }
}
