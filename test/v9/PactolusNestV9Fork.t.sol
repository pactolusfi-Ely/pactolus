// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OpenCheck} from "./OpenCheck.sol";
import {Test, console2} from "forge-std/Test.sol";
import {PactolusVaultV9, PactolusVaultV9Module, PactolusVaultV9Base} from "../../src/PactolusVaultV9.sol";
import {PactolusFactoryNestV9} from "../../src/PactolusFactoryNestV9.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {PactolusCheckV9} from "../../src/PactolusCheckV9.sol";
import {OpenVaultV9, IFactoryOpen, IVaultOpen} from "../../script/OpenVaultV9.s.sol";
import {PoolKey, IPoolManager, IStateView} from "../../src/interfaces/IUniswapV4.sol";
import {Ex, IERC20y} from "./PactolusV9Fork.t.sol";

/// Pactolus V8 vaults on Nest's live Uniswap v4 pools (Elysium fork): USDC/WHYPE (tick spacing 10) and
/// WHYPE/KNTQ (tick spacing 50), both with Nest's per-pool upgradeable hook.
contract PactolusNestV9ForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant HOOK_USDC = 0xBA9D1F542E82289aA658049Aaa8C575340D43DE3;
    address constant HOOK_KNTQ = 0xd47020285b80Bb3f4a4BcbDf4f4D2891ba24BDe3;
    address constant HOOK_FACTORY = 0x24c1E5076230a496083a23D7c00482D982A06171; // Nest's
    address constant TREASURY = 0x4e431A0b9be857419C26bD6fFFC9966b9cB7a639;
    bytes32 constant IMPL_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    PactolusFactoryNestV9 factory;
    PactolusVaultV9 vault;
    PoolKey key;
    Ex trader;
    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        PactolusVaultV9 impl = new PactolusVaultV9(address(new PactolusVaultV9Module()));
        factory = new PactolusFactoryNestV9(
            PM, SV, address(impl), address(new PactolusMathV9(30)), owner, keeper, TREASURY, 1000, 2500,
            type(uint256).max, 1 days, HOOK_USDC, address(new OpenCheck()), HOOK_FACTORY
        );
        key = PoolKey(USDC, WHYPE, 0x800000, 10, HOOK_USDC);
        vm.prank(alice);
        vault = PactolusVaultV9(payable(factory.createVault(key, 460)));
        trader = new Ex(PM, key);
        deal(USDC, address(trader), 1e15);
        deal(WHYPE, address(trader), 1e27);
        address[2] memory us = [alice, bob];
        for (uint256 i; i < 2; i++) {
            deal(USDC, us[i], 1_000_000e6);
            deal(WHYPE, us[i], 100_000e18);
            vm.startPrank(us[i]);
            IERC20y(USDC).approve(address(vault), type(uint256).max);
            IERC20y(WHYPE).approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
        vm.prank(alice);
        vault.deposit(20_000e6, 400e18, 0, alice);
    }

    function _follow(uint256 maxSteps) internal {
        for (uint256 i; i < maxSteps; i++) {
            vm.warp(vm.getBlockTimestamp() + 2 minutes + 1);
            (uint160 pool,) = vault.sqrtPrice();
            uint160 ref = vault.refSqrtPriceX96();
            uint160 next;
            if (pool >= ref) next = uint160(uint256(ref) * 10_024 / 10_000) < pool ? uint160(uint256(ref) * 10_024 / 10_000) : pool;
            else next = uint160(uint256(ref) * 9_976 / 10_000) > pool ? uint160(uint256(ref) * 9_976 / 10_000) : pool;
            vm.prank(keeper);
            vault.postReferencePrice(next);
            if (next == pool) return;
        }
    }

    /// value in USDC units (token0)
    function _value(uint256 a0, uint256 a1) internal view returns (uint256) {
        (uint160 p,) = vault.sqrtPrice();
        return a0 + a1 * (uint256(1) << 96) / p * (uint256(1) << 96) / p; // price = WHYPE per USDC
    }

    function test_setupAndChecks() public view {
        assertEq(vault.hooks(), HOOK_USDC);
        assertEq(vault.owner(), address(factory));
        assertGt(vault.positionLiquidity(), 0, "liquidity added through Nest's hook");
        assertEq(factory.hookImpl(), 0xbb1776161aADf73702cA1d2B5dFd44332B5E2DDF);
        assertTrue(factory.hookUsable(HOOK_KNTQ, keccak256(abi.encode(PoolKey(WHYPE, KNTQ, 0x800000, 50, HOOK_KNTQ)))));
        assertEq(vault.symbol(), "pNUSDC-WHYPE");
    }

    function test_everyVaultHasACheck() public {
        address other = address(new OpenCheck());
        address impl = factory.implementation(); address math = factory.pricer();
        vm.expectRevert(PactolusFactoryNestV9.BadConfig.selector);
        new PactolusFactoryNestV9(PM, SV, impl, math, owner, keeper, TREASURY, 1000, 2500, 0, 1 days, HOOK_USDC, address(0), HOOK_FACTORY);
        assertEq(vault.oracle(), factory.priceCheck());
        vm.startPrank(owner);
        factory.proposeOracle(USDC, WHYPE, other);
        vm.expectRevert(PactolusFactoryNestV9.NotReady.selector); factory.applyOracle(); // a vault exists: behind the timelock
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        factory.applyOracle();
        assertEq(PactolusVaultV9(payable(factory.createVault(key, 800))).oracle(), other);
        vm.stopPrank();
    }

    function test_refusals() public {
        // a Nest hook used with a key of another pool (hook bound to USDC/WHYPE)
        vm.expectRevert(PactolusFactoryNestV9.HookNotAllowed.selector);
        factory.createVault(PoolKey(WHYPE, KNTQ, 0x800000, 50, HOOK_USDC), 1000);
        // hookless pool: not this factory's job
        vm.expectRevert(PactolusFactoryNestV9.HookNotAllowed.selector);
        factory.createVault(PoolKey(USDC, WHYPE, 3000, 60, address(0)), 600);
        // same address bits, different code
        address fake = address(uint160(0x1234) << 16 | uint160(HOOK_USDC) & 0x3fff);
        vm.etch(fake, HOOK_USDC.code);
        vm.store(fake, IMPL_SLOT, vm.load(HOOK_USDC, IMPL_SLOT));
        // same proxy code + impl, but its poolId points at the real pool, not this key
        vm.expectRevert(PactolusFactoryNestV9.HookNotAllowed.selector);
        factory.createVault(PoolKey(USDC, WHYPE, 0x800000, 10, fake), 460);
        // duplicate (pool, width)
        vm.expectRevert(PactolusFactoryNestV9.Exists.selector);
        factory.createVault(key, 460);
        // only the owner manages vaults
        vm.expectRevert(PactolusFactoryNestV9.NotOwner.selector);
        factory.ownerCall(address(vault), abi.encodeCall(PactolusVaultV9Module.setCap, (1)));
        vm.prank(owner);
        factory.ownerCall(address(vault), abi.encodeCall(PactolusVaultV9Module.setCap, (1)));
        assertEq(vault.maxTotalSupply(), 1);
    }

    /// a hook that looks right in every way counts only if Nest's factory made it, and for this pool
    function test_hookNeedsNestsRecord() public {
        PoolKey memory k = PoolKey(WHYPE, KNTQ, 0x800000, 50, address(uint160(0x1234) << 16 | uint160(HOOK_KNTQ) & 0x3fff));
        bytes32 id = keccak256(abi.encode(k));
        vm.etch(k.hooks, HOOK_KNTQ.code);
        vm.store(k.hooks, IMPL_SLOT, vm.load(HOOK_KNTQ, IMPL_SLOT));
        vm.mockCall(k.hooks, abi.encodeWithSignature("poolId()"), abi.encode(id));
        assertEq(k.hooks.codehash, factory.hookProxyCodeHash());
        assertTrue(factory.approvedHookImpl(factory.hookImplOf(k.hooks)));
        assertFalse(factory.hookUsable(k.hooks, id));
        vm.expectRevert(PactolusFactoryNestV9.HookNotAllowed.selector);
        factory.createVault(k, 2000);
        // with the record, and nothing else changed, it is one
        vm.mockCall(HOOK_FACTORY, abi.encodeWithSignature("poolIdOf(address)", k.hooks), abi.encode(id));
        assertTrue(factory.hookUsable(k.hooks, id));
        vm.mockCall(HOOK_FACTORY, abi.encodeWithSignature("poolIdOf(address)", k.hooks), abi.encode(bytes32(uint256(1))));
        assertFalse(factory.hookUsable(k.hooks, id));
    }

    function test_constructorAsksTheHookFactory() public {
        (address impl, address math, address chk) = (factory.implementation(), factory.pricer(), factory.priceCheck());
        vm.mockCall(HOOK_FACTORY, abi.encodeWithSignature("poolIdOf(address)", HOOK_USDC), abi.encode(bytes32(0)));
        vm.expectRevert(PactolusFactoryNestV9.BadConfig.selector);
        new PactolusFactoryNestV9(PM, SV, impl, math, owner, keeper, TREASURY, 1000, 2500, 0, 1 days, HOOK_USDC, chk, HOOK_FACTORY);
        vm.expectRevert(); // no such factory
        new PactolusFactoryNestV9(PM, SV, impl, math, owner, keeper, TREASURY, 1000, 2500, 0, 1 days, HOOK_USDC, chk, address(0));
    }

    function test_ownerCreatesOfficialInOneStep() public {
        vm.prank(alice);
        vm.expectRevert(PactolusFactoryNestV9.NotOwner.selector);
        factory.createOfficial(key, 800);
        vm.prank(alice);
        address strangers = factory.createVault(key, 800);
        vm.prank(owner);
        address v = factory.createOfficial(key, 800); // the place is taken by somebody else's: still possible
        assertTrue(factory.official(v) && !factory.official(strangers) && v != strangers);
        assertEq(factory.creatorOf(v), owner);
    }

    /// OpenVaultV9 on a vault that its factory owns: the same checks as for any other, and the cap goes through the factory
    function test_openingANestVault() public {
        OpenVaultV9 s = new OpenVaultV9();
        address second = makeAddr("second");
        PactolusCheckV9 chk = new PactolusCheckV9(owner, second, address(0), 1 days, 15 minutes, 100);
        PactolusFactoryNestV9 f = new PactolusFactoryNestV9(PM, SV, factory.implementation(), factory.pricer(), owner, keeper, TREASURY,
            1000, 2500, 0, 1 days, HOOK_USDC, address(chk), HOOK_FACTORY);
        IFactoryOpen o = IFactoryOpen(address(f));
        OpenVaultV9.Want memory w = OpenVaultV9.Want(key, 1200, owner, keeper, second);
        vm.prank(alice); f.createVault(key, 1200);
        vm.expectRevert(bytes("no official vault for this pool and width")); s.checkOpen(o, w);
        vm.prank(owner); vault = PactolusVaultV9(payable(f.createOfficial(key, 1200)));
        assertEq(vault.owner(), address(f));
        vm.expectRevert(bytes("its price check has no outside price for it")); s.checkOpen(o, w);
        (address[] memory a, uint160[] memory p) = (new address[](1), new uint160[](1));
        a[0] = address(vault);
        (p[0],) = vault.sqrtPrice();
        vm.prank(owner); chk.setOutsidePrice(a, true);
        vm.expectRevert(bytes("a price is missing or the pool is away from it: is keeper/prices.js running?")); s.checkOpen(o, w);
        vm.prank(second); chk.post(a, p, uint64(vm.getBlockTimestamp()));
        assertEq(s.checkOpen(o, w), address(vault));
        w.owner = alice; vm.expectRevert(bytes("not made by or not owned by the owner")); s.checkOpen(o, w); w.owner = owner;
        w.keeper = alice; vm.expectRevert(bytes("another keeper")); s.checkOpen(o, w); w.keeper = keeper;
        w.signer = alice; vm.expectRevert(bytes("no second key")); s.checkOpen(o, w); w.signer = second;
        vm.mockCall(address(vault), abi.encodeWithSignature("owner()"), abi.encode(address(factory))); // of another factory
        vm.expectRevert(bytes("not made by or not owned by the owner")); s.checkOpen(o, w);
        vm.clearMockedCalls();
        // room for the first deposit, then for everybody
        IVaultOpen v = IVaultOpen(address(vault));
        (uint256 cap, uint256 in0, uint256 in1) = s.firstCap(v, 1_000);
        bytes memory set = abi.encodeCall(IVaultOpen.setCap, (cap));
        vm.prank(alice); vm.expectRevert(PactolusFactoryNestV9.NotOwner.selector); o.ownerCall(address(vault), set);
        vm.prank(owner); o.ownerCall(address(vault), set);
        assertApproxEqAbs(s.allows(address(vault)), 1_100, 1);
        vm.startPrank(alice);
        IERC20y(USDC).approve(address(vault), type(uint256).max);
        IERC20y(WHYPE).approve(address(vault), type(uint256).max);
        vault.deposit(in0, in1, 0, alice);
        vm.stopPrank();
        assertEq(s.checkVault(o, w), address(vault));
        s.checkFirst(v, alice);
        cap = s.capFor(v, 25_000);
        vm.prank(owner); o.ownerCall(address(vault), abi.encodeCall(IVaultOpen.setCap, (cap)));
        assertApproxEqAbs(s.allows(address(vault)), 25_000, 1);
    }

    function test_vaultsStayWithTheFactory() public {
        vm.startPrank(owner);
        vm.expectRevert(PactolusFactoryNestV9.BadConfig.selector);
        factory.ownerCall(address(vault), abi.encodeCall(PactolusVaultV9Module.transferOwnership, (owner)));
        factory.ownerCall(address(vault), abi.encodeCall(PactolusVaultV9Module.revokeKeeper, ()));
        vm.stopPrank();
        assertEq(vault.owner(), address(factory));
        assertEq(vault.keeper(), address(0));
    }

    function test_firstVaultDropsAQueuedCheck() public {
        address other = address(new OpenCheck());
        PactolusFactoryNestV9 f = new PactolusFactoryNestV9(PM, SV, factory.implementation(), factory.pricer(), owner, keeper, TREASURY,
            1000, 2500, 0, 1 days, HOOK_USDC, factory.priceCheck(), HOOK_FACTORY);
        vm.startPrank(owner);
        f.proposeOracle(USDC, WHYPE, other);
        f.createOfficial(key, 460);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        vm.expectRevert(PactolusFactoryNestV9.NotReady.selector);
        f.applyOracle();
        f.proposeOracle(USDC, WHYPE, other);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        f.createOfficial(key, 800);
        f.applyOracle();
        assertEq(f.oracleFor(USDC, WHYPE), other);
        vm.stopPrank();
    }

    function test_keeperRoleOfTheFactoryEndsAtOnce() public {
        vm.prank(alice);
        vm.expectRevert(PactolusFactoryNestV9.NotOwner.selector);
        factory.revokeKeeper();
        vm.prank(owner);
        factory.revokeKeeper();
        assertEq(factory.keeper(), address(0));
        vm.prank(keeper);
        vm.expectRevert(PactolusFactoryNestV9.NotOwner.selector);
        factory.guardPause(address(vault));
        vm.prank(owner);
        factory.guardPause(address(vault));
        assertTrue(vault.paused());
        // the vault's own keeper is another matter
        assertEq(vault.keeper(), keeper);
    }

    function test_narrowWidthsAndHugeSuppliesAreRefused() public {
        vm.expectRevert(PactolusFactoryNestV9.BadConfig.selector); factory.createVault(key, 440);
        vm.expectRevert(PactolusFactoryNestV9.BadConfig.selector); factory.createVault(key, 470);
        vm.mockCall(WHYPE, abi.encodeWithSignature("totalSupply()"), abi.encode(uint256(1) << 127));
        vm.expectRevert(PactolusFactoryNestV9.BadConfig.selector); factory.createVault(key, 480); // more than Uniswap v4 can count
        vm.clearMockedCalls();
        factory.createVault(key, 480);
    }

    function test_feesCompoundAndWithdraw() public {
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        vm.prank(bob);
        vault.deposit(t0, t1, 0, bob);
        uint256 bobShares = vault.balanceOf(bob);
        (uint256 in0, uint256 in1) = (1_000_000e6 - IERC20y(USDC).balanceOf(bob), 100_000e18 - IERC20y(WHYPE).balanceOf(bob));
        for (uint256 i; i < 15; i++) {
            uint256 got = trader.swap(true, 30_000e6);  // buy WHYPE with USDC
            trader.swap(false, got);                    // and sell it back
        }
        _follow(10);
        vault.compound();
        assertGt(vault.owed0() + vault.owed1(), 0, "LP fees earned on the Nest pool");
        vm.prank(bob);
        (uint256 o0, uint256 o1) = vault.withdraw(bobShares, 0, 0, bob);
        console2.log("bob in  (USDC units):", _value(in0, in1));
        console2.log("bob out (USDC units):", _value(o0, o1));
        assertGt(_value(o0, o1), _value(in0, in1), "bob got back more than he put in");
    }

    function test_rebalanceThroughNestHook() public {
        int24 up = vault.upper();
        for (uint256 i; i < 200; i++) {
            (, int24 tw) = vault.sqrtPrice();
            if (tw > up - vault.edgeTicks() + 10) break;
            trader.swap(false, 50e18); // sell WHYPE: price (WHYPE per USDC) goes up
        }
        for (uint256 d; d < 24; d++) {
            _follow(40);
            vm.warp(vm.getBlockTimestamp() + 1 hours);
        }
        _follow(40);
        vm.prank(keeper);
        vault.rebalance();
        assertGt(vault.upper(), up, "range moved");
        (, int24 tk) = vault.sqrtPrice();
        assertTrue(tk >= vault.lower() && tk < vault.upper(), "price inside the new range");
        uint256 all = vault.balanceOf(alice);
        vm.prank(alice);
        (uint256 o0, uint256 o1) = vault.withdraw(all, 0, 0, alice);
        assertEq(vault.totalSupply(), 1_000_000, "everyone out (1,000,000 locked starter shares)");
        assertGt(o0 + o1, 0);
    }

    function test_hookUpgradePausesButWithdrawWorks() public {
        vm.expectRevert(PactolusFactoryNestV9.HookUnchanged.selector);
        factory.pauseIfHookChanged(address(vault));
        // Nest upgrades the hook (simulated: same code behind a new address)
        address newImpl = makeAddr("nestHookV2");
        vm.etch(newImpl, factory.hookImpl().code);
        vm.store(HOOK_USDC, IMPL_SLOT, bytes32(uint256(uint160(newImpl))));
        assertTrue(factory.hookChanged(address(vault)));
        factory.pauseIfHookChanged(address(vault)); // anyone
        assertTrue(vault.paused());
        vm.prank(bob);
        vm.expectRevert(PactolusVaultV9Base.IsPaused.selector);
        vault.deposit(1000e6, 10e18, 0, bob);
        // no new vaults on the upgraded hook, and no unpause until it is approved
        vm.expectRevert(PactolusFactoryNestV9.HookNotAllowed.selector);
        factory.createVault(key, 800);
        vm.prank(owner);
        vm.expectRevert(PactolusFactoryNestV9.HookNotAllowed.selector);
        factory.ownerCall(address(vault), abi.encodeCall(PactolusVaultV9Module.setPaused, (false)));
        // withdrawals keep working
        uint256 half = vault.balanceOf(alice) / 2;
        vm.prank(alice);
        (uint256 o0, uint256 o1) = vault.withdraw(half, 0, 0, alice);
        assertGt(o0 + o1, 0);
        // Pactolus re-tests, approves through the timelock, unpauses
        vm.prank(owner);
        factory.proposeHookImpl(newImpl);
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        vm.startPrank(owner);
        factory.applyHookImpl();
        factory.ownerCall(address(vault), abi.encodeCall(PactolusVaultV9Module.setPaused, (false)));
        vm.stopPrank();
        assertFalse(vault.paused());
    }

    function test_kntqPool() public {
        PoolKey memory k = PoolKey(WHYPE, KNTQ, 0x800000, 50, HOOK_KNTQ);
        vm.prank(bob);
        PactolusVaultV9 v = PactolusVaultV9(payable(factory.createVault(k, 2000)));
        deal(KNTQ, bob, 10_000_000e18);
        vm.startPrank(bob);
        IERC20y(WHYPE).approve(address(v), type(uint256).max);
        IERC20y(KNTQ).approve(address(v), type(uint256).max);
        v.deposit(100e18, 1_000_000e18, 0, bob);
        uint256 s = v.balanceOf(bob);
        (uint256 o0, uint256 o1) = v.withdraw(s, 0, 0, bob);
        vm.stopPrank();
        assertGt(o0 + o1, 0);
        assertEq(v.symbol(), "pNWHYPE-KNTQ");
    }

    function _tradeInPlace(uint256 rounds) internal {
        for (uint256 i; i < rounds; i++) trader.swap(false, trader.swap(true, 20_000e6));
    }

    /// everyone, large or small, can leave with fees waiting and the price outside the range, also while paused
    function test_leaveOutsideTheRangeWithFeesWaiting() public {
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        vm.prank(bob);
        vault.deposit(t0 / 20, t1 / 20, 0, bob);
        _tradeInPlace(5);
        for (uint256 i; i < 300; i++) {
            (, int24 tk) = vault.sqrtPrice();
            if (tk > vault.upper() + 20) break;
            trader.swap(false, 50e18);
        }
        (, int24 tkNow) = vault.sqrtPrice();
        assertGt(tkNow, vault.upper());
        vm.prank(keeper);
        factory.guardPause(address(vault));
        address[2] memory us = [bob, alice];
        for (uint256 i; i < 2; i++) {
            uint256 s = vault.balanceOf(us[i]);
            vm.prank(us[i]);
            (uint256 o0, uint256 o1) = vault.withdraw(s, 0, 0, us[i]);
            assertGt(o0 + o1, 0);
        }
        assertEq(vault.totalSupply(), 1_000_000);
    }

    /// a leaver gets the same share as everyone else: the others' value per share does not move
    function test_leavingIsFairWithFeesWaiting() public {
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        vm.prank(bob);
        vault.deposit(t0 / 20, t1 / 20, 0, bob);
        _tradeInPlace(10);
        uint256 id = vm.snapshotState();
        vault.compound();                                  // what is really there once the fees are in
        uint256 s = vault.balanceOf(bob);
        uint256 supply = vault.totalSupply();
        (t0, t1) = vault.getTotalAmounts();
        uint256 fair = _value(t0 * s / supply, t1 * s / supply);
        vm.revertToState(id);
        vm.prank(bob);
        (uint256 o0, uint256 o1) = vault.withdraw(s, 0, 0, bob);
        assertApproxEqRel(_value(o0, o1), fair, 1e14);
    }

    /// pending fees are 0 before the first collection, then show what arrives
    function test_pendingFeesShowWhatArrives() public {
        _tradeInPlace(5);
        (uint256 f0, uint256 f1) = vault.pendingFees();
        assertEq(f0 + f1, 0);
        vault.compound();
        for (uint256 r; r < 3; r++) {
            _tradeInPlace(5);
            (f0, f1) = vault.pendingFees();
            uint256 before0 = vault.owed0() + vault.creatorOwed0();
            uint256 before1 = vault.owed1() + vault.creatorOwed1();
            vault.compound();
            assertGt(f0, 0);
            assertApproxEqRel((vault.owed0() + vault.creatorOwed0() - before0) * 10, f0, 1e15);
            assertApproxEqRel((vault.owed1() + vault.creatorOwed1() - before1) * 10, f1, 1e15);
        }
    }

    /// queued defaults do not bring a key back that was revoked in between; those with another key stay
    function test_revokedKeeperStaysAway() public {
        address next = makeAddr("next keeper");
        vm.startPrank(owner);
        factory.proposeDefaults(PactolusFactoryNestV9.Defaults(keeper, TREASURY, 800, 2500));
        factory.revokeKeeper();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.expectRevert(PactolusFactoryNestV9.NotReady.selector);
        factory.applyDefaults();
        factory.proposeDefaults(PactolusFactoryNestV9.Defaults(next, TREASURY, 800, 2500));
        factory.revokeKeeper();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        factory.applyDefaults();
        vm.stopPrank();
        assertEq(factory.keeper(), next);
    }
}
