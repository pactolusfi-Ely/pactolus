// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusVaultV3} from "../reference/PactolusVaultV3.sol";
import {PactolusFactoryV3} from "../reference/PactolusFactoryV3.sol";
import {PoolKey, IPoolManager, IStateView, ModifyLiquidityParams, SwapParams, IUnlockCallback} from "../src/interfaces/IUniswapV4.sol";
import {MockToken, Router, IPoolManagerInit} from "./PactolusVaultFork.t.sol";

/// accomplice: exact-price pushes + JIT liquidity (after the round-2 reviewer's harness)
contract Att is IUnlockCallback {
    IPoolManager pm; IStateView sv; PoolKey key; bytes32 id;
    constructor(IPoolManager _pm, IStateView _sv, PoolKey memory k) { pm = _pm; sv = _sv; key = k; id = keccak256(abi.encode(k)); }
    receive() external payable {}
    function swapTo(uint160 lim) external {
        (uint160 cur,,,) = sv.getSlot0(id);
        if (cur == lim) return;
        pm.unlock(abi.encode(uint8(1), abi.encode(lim < cur, lim)));
    }
    function liq(int24 l, int24 u, int256 d) external { pm.unlock(abi.encode(uint8(0), abi.encode(l, u, d))); }
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (uint8 a, bytes memory args) = abi.decode(data, (uint8, bytes));
        int256 delta;
        if (a == 0) {
            (int24 l, int24 u, int256 d) = abi.decode(args, (int24, int24, int256));
            (delta,) = pm.modifyLiquidity(key, ModifyLiquidityParams(l, u, d, bytes32(0)), "");
        } else {
            (bool z, uint160 lim) = abi.decode(args, (bool, uint160));
            delta = pm.swap(key, SwapParams(z, -int256(1e30), lim), "");
        }
        _s(key.currency0, int128(delta >> 128));
        _s(key.currency1, int128(delta));
        return "";
    }
    function _s(address c, int128 amt) internal {
        if (amt < 0) {
            uint256 owe = uint256(uint128(-amt));
            if (c == address(0)) pm.settle{value: owe}();
            else { pm.sync(c); MockToken(c).transfer(address(pm), owe); pm.settle(); }
        } else if (amt > 0) pm.take(c, address(this), uint256(uint128(amt)));
    }
}

contract RevertingRecipient { receive() external payable { revert("no"); } }

contract RefundAttacker {
    PactolusVaultV3 v; Router r; bool armed;
    constructor(PactolusVaultV3 _v, Router _r, MockToken g) { v = _v; r = _r; g.approve(address(_v), type(uint256).max); }
    receive() external payable { if (armed) { armed = false; r.swap(true, 400 ether); } }
    function go(uint256 a0, uint256 a1) external payable { armed = true; v.deposit{value: msg.value}(a0, a1, 0, address(this)); }
}

contract PactolusVaultV3ForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    uint160 constant FAIR = uint160(2 ** 96);
    uint32 constant DELAY = 1 days;

    MockToken gold;
    PoolKey key;
    Router router;
    Att att;
    PactolusFactoryV3 factory;
    PactolusVaultV3 vault;
    address keeper = makeAddr("keeper");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function _setup(uint24 fee, int24 ts, int256 bgLiq) internal {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        gold = new MockToken();
        key = PoolKey(address(0), address(gold), fee, ts, address(0));
        IPoolManagerInit(address(PM)).initialize(key, FAIR);
        router = new Router(PM, key);
        vm.deal(address(router), 1e30);
        gold.mint(address(router), 1e30);
        router.addLiquidity(-60_000 / ts * ts, 60_000 / ts * ts, bgLiq);
        att = new Att(PM, SV, key);
        vm.deal(address(att), 1e30);
        gold.mint(address(att), 1e30);
        factory = new PactolusFactoryV3(PM, SV, address(this), keeper, treasury, DELAY);
        vault = PactolusVaultV3(payable(factory.createVault(key, -600, 600, 1000, 1e30, FAIR, "p", "p")));
        for (uint256 i; i < 2; i++) {
            address u = i == 0 ? alice : bob;
            vm.deal(u, 1_000 ether);
            gold.mint(u, 1_000 ether);
            vm.prank(u);
            gold.approve(address(vault), type(uint256).max);
        }
        // reference + anchor are seeded by the owner at creation
    }

    function setUp() public { _setup(3000, 60, 100_000 ether); }

    // ---------------------------------------------------------------- helpers
    function _skip(uint256 s) internal { vm.warp(vm.getBlockTimestamp() + s); }
    function _sqrt(uint256 x) internal pure returns (uint256 z) { z = x; uint256 y = (x + 1) / 2; while (y < z) { z = y; y = (x / y + y) / 2; } }
    function _mulP(uint160 s, uint256 priceE18) internal pure returns (uint160) { return uint160(uint256(s) * _sqrt(priceE18 * 1e18) / 1e18); }
    function _vaultValue() internal view returns (uint256) { (uint256 a, uint256 b) = vault.getTotalAmounts(); return a + b; } // at FAIR 1:1
    function _attValue() internal view returns (uint256) { return address(att).balance + gold.balanceOf(address(att)); }
    function _deposit(address u, uint256 a) internal returns (uint256 s) { vm.prank(u); (s,,) = vault.deposit{value: a}(a, a, 0, u); }

    /// honest keeper step toward the pool (~0.45%)
    function _step() internal {
        (uint160 pool,) = vault.sqrtPrice();
        uint160 ref = vault.refSqrtPriceX96();
        uint160 next = pool > ref ? uint160(uint256(ref) * 1.00224e18 / 1e18) : uint160(uint256(ref) * 0.99776e18 / 1e18);
        if (pool > ref ? next > pool : next < pool) next = pool;
        vm.prank(keeper);
        vault.postReferencePrice(next);
    }

    function _catchUp() internal returns (uint256 posts) {
        for (uint256 i; i < 300; i++) {
            (uint160 pool,) = vault.sqrtPrice();
            uint160 ref = vault.refSqrtPriceX96();
            _skip(2 minutes);
            _step();
            posts++;
            if (ref == pool) return posts;
        }
    }

    // ---------------------------------------------------------------- normal operation
    function test_lifecycle() public {
        uint256 sa = _deposit(alice, 100 ether);
        uint256 sb = _deposit(bob, 50 ether);
        assertApproxEqRel(sb * 2, sa, 0.001e18);

        for (uint256 i; i < 20; i++) { router.swap(true, 20 ether); router.swap(false, 20 ether); }
        _skip(2 minutes); _step();
        vault.compound();
        (uint256 o0, uint256 o1) = (vault.owed0(), vault.owed1());
        assertGt(o0 + o1, 0, "performance fee set aside");
        vault.claimFees();
        assertEq(treasury.balance, o0); assertEq(gold.balanceOf(treasury), o1);

        // middle of the range: nothing to do
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV3.NotNeeded.selector);
        vault.rebalance();

        // a real ~5% fall: reference follows within ~40 min, the anchor over hours; then the vault re-centres on it
        router.swap(true, 2_700 ether);
        (, int24 tick) = vault.sqrtPrice();
        console2.log("tick after the fall", tick);
        _catchUp();
        _skip(20 hours);                         // anchor leaks up to 5%/day
        _skip(2 minutes); _step();
        vm.prank(keeper);
        vault.rebalance();
        (, int24 t2) = vault.sqrtPrice();
        console2.log("new range lower", vault.lower()); console2.log("new range upper", vault.upper());
        assertTrue(t2 >= vault.lower() && t2 < vault.upper(), "back in range, centred on the anchor");
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV3.TooSoon.selector);
        vault.rebalance();

        vm.prank(alice); (uint256 w0, uint256 w1) = vault.withdraw(sa, 0, 0, alice);
        vm.prank(bob);   (uint256 x0, uint256 x1) = vault.withdraw(sb, 0, 0, bob);
        assertApproxEqRel(w0 + w1, 2 * (x0 + x1), 0.003e18, "pro-rata exits");
    }

    function test_withdrawAlwaysWorks() public {
        uint256 s = _deposit(alice, 10 ether);
        for (uint256 i; i < 5; i++) { router.swap(true, 50 ether); router.swap(false, 50 ether); }
        vault.setPaused(true);
        vault.setFeeRecipient(address(new RevertingRecipient()));
        vault.revokeKeeper();
        _skip(3 days);
        vm.prank(alice);
        (uint256 w0, uint256 w1) = vault.withdraw(s, 0, 0, alice);
        assertGt(w0 + w1, 19 ether, "paused + stale + no keeper + reverting fee recipient: still withdraws");
        vm.expectRevert(PactolusVaultV3.TransferFailed.selector);
        vault.claimFees();
    }

    function test_refundCallbackCannotMovePrice() public {
        _deposit(alice, 100 ether);
        RefundAttacker at = new RefundAttacker(vault, router, gold);
        vm.deal(address(at), 300 ether);
        gold.mint(address(at), 300 ether);
        vm.expectRevert(PactolusVaultV3.PriceMoved.selector);
        at.go{value: 200 ether}(100 ether, 100 ether);
    }

    // ---------------------------------------------------------------- round-2 H-1: sandwiched rebalances inside the band
    function test_bandSandwichCannotDrain() public {
        _setup(500, 10, 2_000 ether);            // 0.05% pool, thin background: the reviewer's worst case
        _deposit(alice, 100 ether);
        uint256 v0 = _vaultValue(); uint256 a0 = _attValue();
        uint256 done;
        for (uint256 i; i < 36; i++) {
            _skip(10 minutes);
            _skip(2 minutes);
            uint160 ref = vault.refSqrtPriceX96();
            vm.prank(keeper); vault.postReferencePrice(ref);      // keep the reference fresh (in place)
            bool up = i % 2 == 0;
            att.swapTo(_mulP(ref, up ? 1.014e18 : 0.986e18));     // push to the band's edge
            (, int24 tick) = vault.sqrtPrice();
            att.liq(tick / 10 * 10 - 200, tick / 10 * 10 + 200, 1e24);
            vm.prank(keeper);
            try vault.rebalance() { done++; } catch {}
            att.liq(tick / 10 * 10 - 200, tick / 10 * 10 + 200, -1e24);
            att.swapTo(FAIR);
        }
        uint256 v1 = _vaultValue();
        uint256 loss = v0 > v1 ? (v0 - v1) * 10_000 / v0 : 0;
        console2.log("rebalances that went through:", done);
        console2.log("vault loss bps after 36 legs (v2: 3434):", loss);
        if (_attValue() < a0) console2.log("accomplice lost", a0 - _attValue());
        assertLt(loss, 10, "band sandwich no longer drains");
    }

    // ---------------------------------------------------------------- round-2 H-2: reference ratchet + oscillation
    function test_ratchetDoesNotMoveTheVault() public {
        _setup(500, 10, 2_000 ether);
        _deposit(alice, 100 ether);
        uint256 v0 = _vaultValue();
        // ratchet the reference ~+10% in ~45 minutes with same-block sandwiches
        for (uint256 i; i < 22; i++) {
            _skip(2 minutes);
            uint160 ref = vault.refSqrtPriceX96();
            uint160 target = _mulP(ref, 1.0049e18);
            att.swapTo(target);
            vm.prank(keeper); vault.postReferencePrice(target);
            att.swapTo(FAIR);
        }
        uint256 refUp = uint256(vault.refSqrtPriceX96()) ** 2 * 1e18 / uint256(FAIR) ** 2;
        uint256 anchorUp = uint256(vault.anchorSqrtPriceX96()) ** 2 * 1e18 / uint256(FAIR) ** 2;
        console2.log("reference moved (1e18=0%)", refUp);
        console2.log("anchor moved    (1e18=0%)", anchorUp);
        assertLt(anchorUp, 1.002e18, "anchor barely moves in 45 min");
        // exploit attempt: pool at the ratcheted reference, JIT, keeper triggers
        att.swapTo(vault.refSqrtPriceX96());
        (, int24 tick) = vault.sqrtPrice();
        att.liq(tick / 10 * 10 - 400, tick / 10 * 10 + 400, 1e24);
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV3.BadRange.selector);        // anchor-centred range does not contain the pumped price
        vault.rebalance();
        att.liq(tick / 10 * 10 - 400, tick / 10 * 10 + 400, -1e24);
        att.swapTo(FAIR);
        assertGe(_vaultValue() * 10_000, v0 * 9_995, "vault unharmed (it only earns the attacker's swap fees)");
    }

    /// worst case we accept: an attacker sustains the ratchet for a whole day, so the anchor drifts its full 5%,
    /// then exploits one rebalance. Loss is bounded by the anchor's daily drift.
    function test_dayLongRatchetLossBounded() public {
        _setup(500, 10, 2_000 ether);
        _deposit(alice, 100 ether);
        uint256 v0 = _vaultValue();
        for (uint256 i; i < 720; i++) {                            // 24h of posts, 2 minutes apart
            _skip(2 minutes);
            uint160 ref = vault.refSqrtPriceX96();
            uint256 anchorRatio = uint256(ref) * 1e18 / vault.anchorSqrtPriceX96();
            uint160 target = anchorRatio > 1.0049e18 ? ref : _mulP(ref, 1.0049e18); // keep ref just ahead of the anchor
            att.swapTo(target);
            vm.prank(keeper); vault.postReferencePrice(target);
            att.swapTo(FAIR);
        }
        uint256 anchorUp = uint256(vault.anchorSqrtPriceX96()) ** 2 * 1e18 / uint256(FAIR) ** 2;
        console2.log("anchor after a day of ratcheting (1e18=0%)", anchorUp);
        att.swapTo(vault.refSqrtPriceX96());
        (, int24 tick) = vault.sqrtPrice();
        att.liq(tick / 10 * 10 - 400, tick / 10 * 10 + 400, 1e24);
        vm.prank(keeper);
        try vault.rebalance() {} catch {}
        att.liq(tick / 10 * 10 - 400, tick / 10 * 10 + 400, -1e24);
        att.swapTo(FAIR);
        uint256 v1 = _vaultValue();
        uint256 loss = v0 > v1 ? (v0 - v1) * 10_000 / v0 : 0;
        console2.log("vault loss bps after a full day of attack (v2 one leg: 2187):", loss);
        assertLt(anchorUp, 1.053e18, "anchor drift capped at ~5%/day (compounded)");
        assertLt(loss, 300, "loss bounded by the anchor's daily drift");
    }

    // ---------------------------------------------------------------- roles, timelocks, expiry, bounds
    function test_ownerIsNotKeeperAndTimelocks() public {
        uint160 ref = vault.refSqrtPriceX96();
        vm.expectRevert(PactolusVaultV3.NotKeeper.selector);
        vault.postReferencePrice(ref);
        vm.expectRevert(PactolusVaultV3.NotKeeper.selector);
        vault.rebalance();

        address k2 = makeAddr("k2");
        vault.proposeKeeper(k2);
        vm.expectRevert(PactolusVaultV3.NotReady.selector);
        vault.applyKeeper();
        _skip(DELAY + 3 days + 1);                // expired: must be proposed again
        vm.expectRevert(PactolusVaultV3.NotReady.selector);
        vault.applyKeeper();
        vault.proposeKeeper(k2);
        _skip(DELAY);
        vault.applyKeeper();
        assertEq(vault.keeper(), k2);

        address o2 = makeAddr("o2");
        vault.transferOwnership(o2);
        vm.prank(o2);
        vm.expectRevert(PactolusVaultV3.NotReady.selector);
        vault.acceptOwnership();
        _skip(DELAY);
        vm.prank(o2);
        vault.acceptOwnership();
        assertEq(vault.owner(), o2);
    }

    function test_paramBounds() public {
        PactolusVaultV3.Params memory q;
        q = _sane(); q.minRefInterval = 0;          vm.expectRevert(PactolusVaultV3.BadConfig.selector); vault.proposeParams(q);
        q = _sane(); q.minRebalanceInterval = 0;    vm.expectRevert(PactolusVaultV3.BadConfig.selector); vault.proposeParams(q);
        q = _sane(); q.maxDailyDriftBps = 5000;     vm.expectRevert(PactolusVaultV3.BadConfig.selector); vault.proposeParams(q);
        q = _sane(); q.minRefInterval = 20 minutes; vm.expectRevert(PactolusVaultV3.BadConfig.selector); vault.proposeParams(q);
        vault.proposeParams(_sane());
        vm.expectRevert(PactolusFactoryV3.BadConfig.selector);
        new PactolusFactoryV3(PM, SV, address(this), keeper, treasury, 0);
        vm.expectRevert();                          // range too narrow for the 4-spacing minimum
        factory.createVault(key, -60, 60, 1000, 1e30, FAIR, "x", "x");
    }

    function _sane() internal pure returns (PactolusVaultV3.Params memory) {
        return PactolusVaultV3.Params(15 minutes, 150, 50, 2 minutes, 500, 50, 6000, 10 minutes);
    }

    // ---------------------------------------------------------------- audit v3 fixes
    /// H-1: a keeper + accomplice can no longer plant the anchor while the vault is empty
    function test_keeperCannotPlantAnchorBeforeFirstDeposit() public {
        assertEq(vault.totalSupply(), 0);
        assertEq(vault.anchorSqrtPriceX96(), FAIR, "seeded by the owner");
        _skip(2 minutes);
        uint160 twice = _mulP(FAIR, 2e18);
        att.swapTo(twice);
        vm.prank(keeper);
        vm.expectRevert(PactolusVaultV3.ReferenceStep.selector);    // no "fresh" path any more: 0.5% steps only
        vault.postReferencePrice(twice);
        // the best it can do is walk: a day of 2-minute steps moves the anchor ≤ ~5%
        for (uint256 i; i < 720; i++) {
            _skip(2 minutes);
            uint160 ref = vault.refSqrtPriceX96();
            uint160 next = _mulP(ref, 1.0049e18);
            if (next > twice) next = twice;
            vm.prank(keeper); vault.postReferencePrice(next);
        }
        uint256 anchorUp = uint256(vault.anchorSqrtPriceX96()) ** 2 * 1e18 / uint256(FAIR) ** 2;
        console2.log("anchor after a day of walking an empty vault (1e18=0%)", anchorUp);
        assertLt(anchorUp, 1.053e18);
    }

    function test_seedMustMatchPool() public {
        vm.expectRevert(PactolusFactoryV3.BadSeed.selector);
        factory.createVault(key, -600, 600, 1000, 1e30, _mulP(FAIR, 1.05e18), "x", "x");
    }

    /// L-1: hooked pools are refused outright
    function test_hookedPoolRefused() public {
        PoolKey memory k = key;
        k.hooks = address(0x1234);
        vm.expectRevert(PactolusFactoryV3.HookedPool.selector);
        factory.createVault(k, -600, 600, 1000, 1e30, FAIR, "x", "x");
    }

    function test_factoryDefaultsTimelocked() public {
        factory.proposeDefaults(makeAddr("evilKeeper"), treasury);
        vm.expectRevert(PactolusFactoryV3.NotReady.selector);
        factory.applyDefaults();
        assertEq(factory.keeper(), keeper, "default keeper unchanged until the timelock passes");
    }
}
