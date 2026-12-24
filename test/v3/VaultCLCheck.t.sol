// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import "./CLBase.sol";
import {PactolusCheckV9} from "../../src/PactolusCheckV9.sol";

/// answers a question about a price in every wrong way; the last one is a yes
contract Broken {
    uint256 immutable how;
    constructor(uint256 h) { how = h; }
    fallback() external {
        if (how == 0) return;
        if (how == 1) assembly { return(0, 31) }
        if (how == 2) assembly { return(0, 64) }
        if (how == 3) assembly { invalid() }
        if (how == 4) assembly { revert(0, 200000) }
        if (how == 5) assembly { for {} 1 {} {} }
        assembly { return(0, 32) }
    }
}

/// The second key's price: what waits for it and what does not, with the check that will be used (PactolusCheckV9)
contract VaultCLCheckTest is CLBase {
    PactolusCheckV9 chk; address second = makeAddr("second");
    bytes4 immutable NONE = PactolusCheckV9.NoFreshPrice.selector; bytes4 immutable FAR = PactolusCheckV9.CheckDisagrees.selector;

    function setUp() public override {
        super.setUp();
        chk = new PactolusCheckV9(owner, second, address(0), 1 days, 15 minutes, 100);
        fac = new PactolusFactoryCL(RF, WHYPE, address(implCL()), address(chk), owner, 1 days);
        vm.startPrank(owner); fac.proposePool(address(POOL)); skip_(1 days); fac.applyPool(address(POOL)); v = fac.createVault(_init()); vm.stopPrank();
        m = PactolusVaultCLModule(address(v));
        for (uint256 i; i < 2; i++) { vm.startPrank(i == 0 ? alice : bob); IERC20(USDC).approve(address(v), type(uint256).max); IERC20(WHYPE).approve(address(v), type(uint256).max); vm.stopPrank(); }
    }
    function _init() internal view returns (PactolusVaultCLBase.Init memory q) { q = init(P); q.oracle = address(chk); }
    function _markAt(uint160 p, uint256 at) internal { (address[] memory a, uint160[] memory q) = (new address[](1), new uint160[](1)); (a[0], q[0]) = (address(v), p); vm.prank(second); chk.post(a, q, uint64(at)); }
    function _mark(uint160 p) internal { _markAt(p, vm.getBlockTimestamp()); }
    function _slow() internal view returns (bytes32) { return keccak256(abi.encode(v.anchorSqrtPriceX96(), v.recentLowSqrtPriceX96(), v.recentHighSqrtPriceX96())); }
    /// both keys follow a move of the market until a rebalance is due
    function _toEdge() internal returns (uint160 p) {
        for (uint256 i = 1; i <= 96; i++) { p = shift(P, edgeBpsCL() * i / 96, false); tr.pushTo(p); _mark(p); keeperFollows(p, 15 minutes); }
        _mark(p);
    }
    function _again() internal { uint160 r = v.refSqrtPriceX96(); vm.prank(keeper); v.postReferencePrice(r); }
    /// all that places funds is refused with `e`
    function _allWait(bytes4 e) internal {
        uint256 h = usdc(1e18); uint128 l = v.positionLiquidity() + v.limitLiquidity();
        vm.startPrank(bob); vm.expectRevert(e); v.deposit(h, 1e18, 0, bob); vm.expectRevert(e); v.deposit(0, 1e18, 0, bob); vm.stopPrank();
        vm.startPrank(keeper); vm.expectRevert(e); v.rebalance(); vm.expectRevert(e); v.redeploy(); vm.expectRevert(e); v.compound(); vm.stopPrank();
        assertEq(v.positionLiquidity() + v.limitLiquidity(), l);
    }
    function _allWork() internal {
        (uint256 t0, uint256 t1) = v.getTotalAmounts(); uint256 q = vm.snapshotState(); dep(bob, t0 / 50, t1 / 50); v.compound(); vm.prank(keeper); v.rebalance(); vm.revertToState(q);
        q = vm.snapshotState(); vm.prank(keeper); v.redeploy(); vm.revertToState(q);
    }

    function test_nothing_is_placed_without_a_fresh_price_nearby() public {
        assertEq(v.oracle(), address(chk)); assertEq(m.currency0(), v.token0()); assertEq(m.currency1(), v.token1());
        vm.prank(alice); vm.expectRevert(NONE); v.deposit(1e8, 1e18, 0, alice); // a new vault waits for the first price
        _mark(P); depBalanced(alice, 100e18); uint160 p = _toEdge(); _allWork();
        uint256 q = vm.snapshotState(); skip_(15 minutes); vm.prank(keeper); v.postReferencePrice(p); _allWork(); skip_(1); _allWait(NONE); vm.revertToState(q);
        q = vm.snapshotState(); skip_(1); _mark(shift(p, 98, true)); _allWork(); skip_(1); _mark(shift(p, 102, true)); _allWait(FAR); skip_(1); _mark(shift(p, 102, false)); _allWait(FAR); vm.revertToState(q);
        vm.prank(owner); chk.removeSigner(); _allWait(NONE);
    }
    function test_every_way_out_and_the_reference_ask_for_nothing() public {
        _mark(P); depBalanced(alice, 100e18); uint256 s = depBalanced(bob, 100e18); vm.prank(owner); chk.removeSigner();
        vm.mockCallRevert(address(chk), bytes(""), bytes("never")); // it does not even answer
        uint160 r = v.refSqrtPriceX96(); tr.pushTo(shift(P, 45, false)); post(sp()); assertGt(v.refSqrtPriceX96(), r, "the reference moves");
        skip_(30 days); tr.pushTo(shift(P, 4000, true));
        vm.startPrank(bob); v.withdraw(s / 4, 0, 0, bob, false); (, uint256 b0) = m.withdrawOne(s / 4, true, 0, bob, false); assertGt(b0, 0);
        m.fetchHeld(0, v.lower(), v.upper(), true); m.fetchHeld(0, v.lower(), v.upper(), false); assertEq(m.claimHeld(false, bob, false), b0); v.withdraw(v.balanceOf(bob), 0, 0, bob, true); vm.stopPrank();
        v.claimFees(); assertEq(v.balanceOf(bob), 0);
    }
    function test_slow_prices_follow_only_what_both_keys_say_and_catch_up_nothing() public {
        _mark(P); depBalanced(alice, 100e18); for (uint256 i = 1; i <= 32; i++) { uint160 s = shift(P, 200 * i / 32, false); tr.pushTo(s); _mark(s); keeperFollows(s, 15 minutes); }
        uint160 p = sp(); assertTrue(v.anchorSqrtPriceX96() != p); bytes32 h = _slow();
        skip_(16 minutes); _again(); assertEq(_slow(), h, "no price");
        for (uint256 i; i < 40; i++) { skip_(15 minutes); _mark(shift(p, 150, i % 2 == 0)); _again(); } assertEq(_slow(), h, "another price");
        // one post after hours counts for the time since the last post, 15 minutes at most
        uint160 a = v.anchorSqrtPriceX96(); (,,,, uint16 daily,,,) = v.params(); uint256 q = vm.snapshotState();
        skip_(60); _mark(p); _again(); uint256 one = v.anchorSqrtPriceX96() - a; assertEq(v.anchorSqrtPriceX96(), v.math().leak(a, p, 60, daily)); vm.revertToState(q);
        skip_(10 hours); _mark(p); _again(); assertEq(v.anchorSqrtPriceX96(), v.math().leak(a, p, 15 minutes, daily)); assertGt(v.anchorSqrtPriceX96() - a, one * 14);
    }
    /// the check is asked about the reference, not about the slow price itself
    function test_a_second_price_at_the_anchor_is_not_enough() public {
        _mark(P); depBalanced(alice, 100e18); for (uint256 i = 1; i <= 40; i++) { uint160 s = shift(P, 200 * i / 40, false); tr.pushTo(s); _mark(s); keeperFollows(s, 3 minutes); }
        uint160 a = v.anchorSqrtPriceX96(); assertFalse(v.math().within(v.refSqrtPriceX96(), a, 120)); bytes32 h = _slow();
        skip_(5 minutes); _mark(a); _again(); assertEq(_slow(), h); skip_(5 minutes); _mark(sp()); _again(); assertTrue(_slow() != h);
    }
    /// shares of a one-sided deposit are priced at the worst of pool, reference and the second key's price
    function test_one_sided_deposits_pay_the_worst_price() public {
        _mark(P); depBalanced(alice, 100e18); uint256 u = usdc(1e18);
        uint256 q = vm.snapshotState(); uint256 s0 = dep(bob, u, 0); vm.revertToState(q); q = vm.snapshotState(); uint256 s1 = dep(bob, 0, 1e18); vm.revertToState(q);
        for (uint256 k; k < 2; k++) { // the second key's price off by 0.9% to either side
            q = vm.snapshotState(); skip_(1); _mark(shift(P, 90, k == 0));
            uint256 q1 = vm.snapshotState(); uint256 a = dep(bob, u, 0); vm.revertToState(q1); uint256 b = dep(bob, 0, 1e18); vm.revertToState(q);
            // a lower price makes token0 worth less, a higher one token1
            (uint256 worse, uint256 same) = k == 0 ? (a * 1e18 / s0, b * 1e18 / s1) : (b * 1e18 / s1, a * 1e18 / s0);
            assertApproxEqRel(worse, 0.9955e18, 0.001e18, "0.9% less, for half of the vault as well"); assertApproxEqRel(same, 1e18, 0.0001e18, "not better");
        }
    }
    function test_the_check_can_be_replaced_never_removed() public {
        PactolusVaultCLBase.Change O = PactolusVaultCLBase.Change.Oracle; vm.startPrank(owner);
        vm.expectRevert(PactolusVaultCLBase.BadConfig.selector); m.queue(O, abi.encode(address(0))); vm.expectRevert(PactolusVaultCLBase.BadConfig.selector); m.queue(O, abi.encode(bob));
        address next = address(new PactolusCheckV9(owner, bob, address(0), 1 days, 15 minutes, 100)); // it has no price yet
        m.queue(O, abi.encode(next)); vm.expectRevert(PactolusVaultCLBase.NotReady.selector); m.execute(O, abi.encode(next)); assertEq(v.oracle(), address(chk));
        skip_(1 days); m.execute(O, abi.encode(next)); assertEq(v.oracle(), next); vm.stopPrank();
    }
    function test_one_key_never_holds_both_roles() public {
        _mark(P); depBalanced(alice, 100e18); bytes memory d = abi.encode(second); vm.startPrank(owner); m.queue(PactolusVaultCLBase.Change.Keeper, d); skip_(1 days); m.execute(PactolusVaultCLBase.Change.Keeper, d); vm.stopPrank();
        _mark(P); vm.prank(second); v.postReferencePrice(P); vm.expectRevert(PactolusCheckV9.OneKeyForBoth.selector); v.compound();
        (bool ok,) = chk.passes(address(v), P); assertFalse(ok);
        uint256 s = v.balanceOf(alice); vm.prank(alice); v.withdraw(s, 0, 0, alice, false);
    }
    function test_factory_gives_every_vault_the_check_and_lists_it() public {
        PactolusVaultCLBase.Init memory q = _init(); address impl = fac.implementation(); vm.startPrank(owner);
        vm.expectRevert(PactolusFactoryCL.BadConfig.selector); new PactolusFactoryCL(RF, WHYPE, impl, bob, owner, 1 days);
        q.oracle = address(0); vm.expectRevert(PactolusFactoryCL.BadConfig.selector); fac.createVault(q); q.oracle = address(open); vm.expectRevert(PactolusFactoryCL.BadConfig.selector); fac.createVault(q);
        q.oracle = address(chk); q.cap = 0; assertEq(fac.vaultFor(address(POOL), widthCL()), address(v));
        vm.recordLogs(); address w = address(fac.createVault(q)); assertTrue(fac.official(w)); assertTrue(fac.official(address(v))); assertEq(fac.creatorOf(w), owner); assertEq(fac.vaultFor(address(POOL), widthCL()), w); assertEq(fac.vaultFor(address(POOL), 2400), address(0));
        { // the events of V9's factory: the same programs read both
            Vm.Log[] memory l = vm.getRecordedLogs(); uint256 n;
            for (uint256 i; i < l.length; i++) {
                if (l[i].emitter != address(fac)) continue;
                n++; assertEq(l[i].topics[1], bytes32(uint256(uint160(w))));
                if (n == 1) { assertEq(l[i].topics[0], keccak256("VaultCreated(address,bytes32,address,int24,int24)")); assertEq(l[i].topics[2], bytes32(uint256(uint160(address(POOL))))); assertEq(l[i].topics[3], bytes32(uint256(uint160(owner)))); assertEq(l[i].data, abi.encode(v.lower(), v.upper())); }
                else { assertEq(l[i].topics[0], keccak256("OfficialSet(address,bool)")); assertEq(l[i].data, abi.encode(true)); }
            }
            assertEq(n, 2);
        }
        assertEq(fac.vaultCount(), 2); assertEq(fac.vaults(1), w); address[] memory all = fac.allVaults(); assertEq(all.length, 2); assertEq(all[0], address(v)); assertEq(all[1], w);
        fac.setOfficial(w, false); assertFalse(fac.official(w)); fac.setOfficial(w, true); assertTrue(fac.official(w)); vm.expectRevert(PactolusFactoryCL.BadConfig.selector); fac.setOfficial(bob, true); vm.stopPrank();
        assertFalse(fac.official(bob)); vm.prank(keeper); vm.expectRevert(PactolusFactoryCL.NotOwner.selector); fac.setOfficial(w, false);
    }
    /// a pair's own check: at once before the first vault, behind the timelock after it, and only for new vaults
    function test_the_check_of_a_pair() public {
        address own = address(new PactolusCheckV9(owner, second, address(0), 1 days, 15 minutes, 100)); PactolusVaultCLBase.Init memory q = _init();
        vm.expectRevert(PactolusFactoryCL.NotOwner.selector); fac.proposeOracle(USDC, WHYPE, own); vm.expectRevert(PactolusFactoryCL.NotOwner.selector); fac.applyOracle();
        vm.startPrank(owner); vm.expectRevert(PactolusFactoryCL.BadConfig.selector); fac.proposeOracle(WHYPE, USDC, own); vm.expectRevert(PactolusFactoryCL.BadConfig.selector); fac.proposeOracle(USDC, WHYPE, bob);
        vm.expectRevert(PactolusFactoryCL.NotReady.selector); fac.applyOracle();
        fac.proposeOracle(USDC, WHYPE, own); vm.expectRevert(PactolusFactoryCL.NotReady.selector); fac.applyOracle(); skip_(1 days - 1); vm.expectRevert(PactolusFactoryCL.NotReady.selector); fac.applyOracle();
        assertEq(fac.checkFor(USDC, WHYPE), address(chk)); skip_(1); fac.applyOracle(); assertEq(fac.checkFor(USDC, WHYPE), own); assertEq(fac.checkFor(RAM, WHYPE), address(chk)); assertEq(v.oracle(), address(chk));
        vm.expectRevert(PactolusFactoryCL.NotReady.selector); fac.applyOracle();
        vm.expectRevert(PactolusFactoryCL.BadConfig.selector); fac.createVault(q); q.oracle = own; assertEq(fac.createVault(q).oracle(), own);
        fac.proposeOracle(USDC, WHYPE, address(0)); skip_(4 days + 1); vm.expectRevert(PactolusFactoryCL.NotReady.selector); fac.applyOracle();
        fac.proposeOracle(USDC, WHYPE, address(0)); skip_(1 days); fac.applyOracle(); assertEq(fac.checkFor(USDC, WHYPE), address(chk));
        PactolusFactoryCL g = new PactolusFactoryCL(RF, WHYPE, fac.implementation(), address(chk), owner, 1 days); g.proposeOracle(USDC, WHYPE, own); g.applyOracle(); assertEq(g.checkFor(USDC, WHYPE), own); vm.stopPrank();
    }
    /// a check that answers nothing, too much, never or without end holds up neither the reference nor a way out
    function test_a_broken_check_is_a_no() public {
        _mark(P); depBalanced(alice, 100e18);
        for (uint256 i; i < 7; i++) {
            uint256 q = vm.snapshotState(); change(PactolusVaultCLBase.Change.Oracle, abi.encode(address(new Broken(i))));
            uint160 to = shift(P, 40, false); tr.pushTo(to); skip_(20 minutes); bytes32 h = _slow();
            uint160 r = shift(P, 30, false); uint256 g = gasleft(); vm.prank(keeper); v.postReferencePrice{gas: 5_000_000}(r); assertLt(g - gasleft(), 1_700_000, "no more than the check may use"); assertEq(v.refSqrtPriceX96(), r); assertEq(v.refUpdatedAt(), vm.getBlockTimestamp());
            assertEq(_slow() != h, i == 6, "only a yes with 32 bytes counts");
            uint256 all = v.balanceOf(alice); wd(alice, all); vm.revertToState(q);
        }
    }
}
