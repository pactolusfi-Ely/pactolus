// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {FeeBox, IVault, IPoolManager, PoolKey, SwapParams} from "../src/FeeBox.sol";
import {FeeRoad, IERC20} from "../src/FeeRoad.sol";

/// Runs the FeeBox against REAL Pactolus V9 code. Nothing is sent. FORK=1 forge test --match-contract FeeBoxLive -j 3
/// Real: the live HYPE/USDC vault with its two price keys' contracts, the Uniswap v4 pool, USDC, FeeRoad.
/// Pretended: the test signs as the vault's keeper and its second key, trades the pool, and calls the chain 99801, because box and
/// road refuse any other. FeeBox itself differs in one thing only: mainnet's USDC address.
contract LiveBox is FeeBox {
    constructor(address o, address v, address b, address a) FeeBox(o, v, b, a) {}

    function _usdc() internal pure override returns (address) {
        return 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    }
}

interface IV9 is IVault {
    function keeper() external view returns (address);
    function owner() external view returns (address);
    function lower() external view returns (int24);
    function upper() external view returns (int24);
    function setPaused(bool) external;
    function revokeKeeper() external;
    function postReferencePrice(uint160) external;
    function rebalance() external;
    function approve(address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
    function incomeOf(address) external view returns (uint256, uint256);
    function deposit(uint256, uint256, uint256, address) external payable returns (uint256, uint256, uint256);
    function withdraw(uint256, uint256, uint256, address) external returns (uint256, uint256);
    function maxTotalSupply() external view returns (uint256);
    function lastRebalance() external view returns (uint64);
}

interface ICheck {
    function signer() external view returns (address);
    function inner() external view returns (address);
    function post(address[] calldata, uint160[] calldata, uint64) external;
}

/// moves the pool's price, and pays the pool's fee for it
contract Mover {
    IPoolManager immutable pm;

    constructor(IPoolManager p) {
        pm = p;
    }

    receive() external payable {}

    function to(PoolKey memory k, uint160 from, uint160 lim) external {
        if (from != lim) pm.unlock(abi.encode(k, lim < from, lim));
    }

    function unlockCallback(bytes calldata d) external returns (bytes memory) {
        (PoolKey memory k, bool down, uint160 lim) = abi.decode(d, (PoolKey, bool, uint160));
        int256 x = pm.swap(k, SwapParams(down, -1e30, lim), "");
        (int128 a, int128 b) = (int128(x >> 128), int128(x));
        if (a < 0) pm.settle{value: uint128(-a)}();
        if (a > 0) pm.take(address(0), address(this), uint128(a));
        if (b > 0) pm.take(k.currency1, address(this), uint128(b));
        if (b < 0) {
            (bool ok,) = address(pm).call(abi.encodeWithSignature("sync(address)", k.currency1));
            ok = ok && IERC20(k.currency1).transfer(address(pm), uint128(-b));
            require(ok);
            pm.settle();
        }
        return "";
    }
}

contract FeeBoxLiveTest is Test {
    IV9 constant V = IV9(0x22eBB2199CDE4d79E775639ECb2c503Db00a3b65);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint256 constant Q96 = 2 ** 96;
    PoolKey key = PoolKey(address(0), USDC, 3000, 60, address(0));
    Mover mover;
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address bot = makeAddr("bot");

    function setUp() public {
        if (!vm.envOr("FORK", false)) vm.skip(true);
        vm.createSelectFork("https://rpc.elysium.kinetiq.xyz", 32_011_370);
        vm.chainId(99801);
        mover = new Mover(IPoolManager(V.poolManager()));
        vm.deal(address(mover), 1e26);
        deal(USDC, address(mover), 1e15);
        _fresh();
    }

    // ---- the world ----
    function _p() internal view returns (uint160 p) {
        (p,) = V.sqrtPrice();
    }

    function _off(uint160 p, int256 bps) internal pure returns (uint160) {
        return uint160(uint256(p) * _root(uint256(10_000 + bps) * 1e32) / 1e18);
    }

    function _root(uint256 y) internal pure returns (uint256 z) {
        z = y;
        uint256 x = y / 2 + 1;
        while (x < z) (z, x) = (x, (y / x + x) / 2);
    }

    function _value(uint256 a0, uint256 a1) internal view returns (uint256) {
        uint256 p = _p();
        return a0 * (p * p / Q96) / Q96 + a1;
    }

    function _worth(uint256 shares) internal view returns (uint256) {
        (uint256 a0, uint256 a1) = V.getTotalAmounts();
        return _value(a0, a1) * shares / V.totalSupply();
    }

    /// both keys post the pool's price
    function _fresh() internal {
        ICheck check = ICheck(V.oracle());
        for (uint256 i; i < 60; i++) {
            (address[] memory a, uint160[] memory q) = (new address[](1), new uint160[](1));
            uint160 p = _p();
            (a[0], q[0]) = (address(V), p);
            vm.prank(check.signer());
            check.post(a, q, uint64(vm.getBlockTimestamp()));
            uint160 r = V.refSqrtPriceX96();
            if (p == r && vm.getBlockTimestamp() - V.refUpdatedAt() < 300) return;
            if (vm.getBlockTimestamp() < V.refUpdatedAt() + 61) vm.warp(vm.getBlockTimestamp() + 61);
            uint256 t = p > r ? uint256(r) * 10_024 / 10_000 : uint256(r) * 9_976 / 10_000;
            if (p > r ? t > p : t < p) t = p;
            vm.prank(V.keeper());
            V.postReferencePrice(uint160(t));
        }
        revert("no fresh price");
    }

    function _move(int256 bps) internal {
        mover.to(key, _p(), _off(_p(), bps));
    }

    function _trades(uint256 n) internal {
        uint160 p = _p();
        for (uint256 i; i < n; i++) {
            mover.to(key, _p(), _off(p, 60));
            mover.to(key, _p(), _off(p, -60));
        }
        mover.to(key, _p(), p);
    }

    function _join(address who, uint256 dollars) internal returns (LiveBox box, uint256 shares) {
        (uint256 t0, uint256 t1) = V.getTotalAmounts();
        uint256 all = _value(t0, t1);
        (uint256 a0, uint256 a1) = (t0 * dollars * 1e6 / all, t1 * dollars * 1e6 / all);
        vm.deal(who, a0);
        deal(USDC, who, a1);
        vm.startPrank(who);
        IERC20(USDC).approve(address(V), a1);
        (shares,,) = V.deposit{value: a0}(a0, a1, 0, who);
        box = new LiveBox(who, address(V), bot, who);
        V.approve(address(box), shares);
        box.park(shares);
        vm.stopPrank();
        (bool ok,) = DEPLOYER.call(abi.encodePacked(bytes32(0), type(FeeRoad).creationCode, abi.encode(who, who)));
        assertTrue(ok && box.road().code.length > 0);
        assertEq(FeeRoad(box.road()).account(), who);
    }

    function _collect(FeeBox box) internal returns (uint256 n) {
        vm.prank(bot);
        n = box.collect(0);
    }

    // ---- what has to hold ----

    function test_real_fees_reach_the_road_and_the_deposit_stays() public {
        (LiveBox box, uint256 shares) = _join(alice, 800);
        uint256 deposit = _worth(shares);
        vm.prank(bot);
        vm.expectRevert(FeeBox.NothingYet.selector); // fees from before are not hers
        box.collect(0);
        _trades(40);
        uint256 grown = _worth(shares) - deposit; // same price as before: this is what the fees added
        assertGt(grown, 1e6);
        uint256 sent = _collect(box);
        assertEq(IERC20(USDC).balanceOf(box.road()), sent);
        assertGe(_worth(V.balanceOf(address(box))) + 1e4, deposit); // to a cent
        assertGt(sent, grown * 97 / 100);
        assertLe(sent, grown * 101 / 100);
        assertEq(address(box).balance, 0);
        // At once again: only the crumb that the box's own sale just paid to the vault as a pool fee.
        vm.prank(bot);
        try box.collect(0) returns (uint256 again) {
            assertLt(again, sent / 500);
        } catch {}
    }

    /// Down 5%, a new range, back up: the deposit has lost value, and still only the counted fees can be taken.
    function test_real_a_loss_and_a_new_range_never_make_the_deposit_spendable() public {
        (LiveBox box, uint256 shares) = _join(alice, 800);
        uint256 deposit = _worth(shares);
        vm.mockCall(ICheck(V.oracle()).inner(), bytes(""), abi.encode(uint160(0))); // the price feeds do not follow a made-up price
        _move(-550);
        _fresh();
        if (vm.getBlockTimestamp() < V.lastRebalance() + 601) vm.warp(V.lastRebalance() + 601);
        for (uint256 i; i < 3; i++) {
            vm.warp(vm.getBlockTimestamp() + 1 days); // the vault's slow price has to come along
            _slowFresh();
        }
        int24 low = V.lower();
        vm.prank(V.keeper());
        V.rebalance();
        assertTrue(V.lower() != low);
        assertLt(_worth(shares), deposit); // a loss
        V.compound();
        (uint256 e0, uint256 e1) = V.incomeOf(address(box));
        uint256 due = _value(e0, e1);
        uint256 before = _worth(V.balanceOf(address(box)));
        uint256 sent = _collect(box);
        assertLe(sent, due * 1001 / 1000 + 2);
        assertGe(_worth(V.balanceOf(address(box))) + due * 1001 / 1000 + 1e4, before);
        _move(500);
        _fresh();
        before = V.balanceOf(address(box));
        sent = _collect(box); // only the fee of that one move
        assertLt(sent, 5e6);
        assertGt(V.balanceOf(address(box)), before * 99 / 100);
    }

    function _slowFresh() internal {
        for (uint256 i; i < 3; i++) {
            uint160 p = _p();
            (address[] memory a, uint160[] memory q) = (new address[](1), new uint160[](1));
            (a[0], q[0]) = (address(V), p);
            ICheck check = ICheck(V.oracle());
            vm.prank(check.signer());
            check.post(a, q, uint64(vm.getBlockTimestamp()));
            vm.prank(V.keeper());
            V.postReferencePrice(p);
            vm.warp(vm.getBlockTimestamp() + 61);
        }
    }

    function test_real_a_bad_price_is_refused_and_a_sandwich_gets_little() public {
        (LiveBox box,) = _join(alice, 800);
        _trades(30);
        uint256 snap = vm.snapshotState();
        uint256 fair = _collect(box);
        vm.revertToState(snap);

        for (uint256 i; i < 2; i++) {
            _move(i == 0 ? int256(-120) : int256(120));
            vm.prank(bot);
            vm.expectRevert(); // the pool is away from both keys' price
            box.collect(0);
            vm.revertToState(snap);
        }
        _move(-90); // as far as it is allowed
        uint256 got = _collect(box);
        emit log_named_uint("fair", fair);
        emit log_named_uint("got ", got);
        assertGt(got, fair * 99 / 100); // and whoever pushed the price paid the vault a fee for it
        vm.revertToState(snap);
        vm.prank(bot);
        vm.expectRevert(FeeBox.Slippage.selector); // the bot's own least amount
        box.collect(fair + 1);

        vm.warp(vm.getBlockTimestamp() + 16 minutes);
        vm.prank(bot);
        vm.expectRevert(); // both prices are old
        box.collect(0);
        // only the keeper's price is new, the second key says nothing
        vm.startPrank(V.keeper());
        V.postReferencePrice(_p());
        vm.stopPrank();
        vm.prank(bot);
        vm.expectRevert(bytes4(keccak256("NoFreshPrice()")));
        box.collect(0);
        _fresh();
        assertGt(_collect(box), 0);
    }

    function test_real_two_users_stay_apart() public {
        (LiveBox a,) = _join(alice, 600);
        (LiveBox b, uint256 sb) = _join(bob, 200);
        assertTrue(a.road() != b.road());
        _trades(40);
        uint256 worthB = _worth(sb);
        uint256 na = _collect(a);
        assertEq(IERC20(USDC).balanceOf(b.road()), 0);
        assertEq(V.balanceOf(address(b)), sb);
        assertApproxEqRel(_worth(sb), worthB, 1e14);
        uint256 nb = _collect(b);
        assertApproxEqRel(na, nb * 3, 0.03e18);
        assertEq(IERC20(USDC).balanceOf(a.road()), na);
        assertEq(IERC20(USDC).balanceOf(b.road()), nb);
    }

    function test_real_leaving_needs_nobody() public {
        (LiveBox box, uint256 shares) = _join(alice, 800);
        _trades(10);
        vm.startPrank(V.owner());
        V.setPaused(true);
        V.revokeKeeper();
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 30 days); // every price is old
        vm.prank(bot);
        vm.expectRevert(FeeBox.NothingYet.selector);
        box.collect(0);
        vm.startPrank(alice);
        box.leave(alice);
        assertEq(V.balanceOf(alice), shares);
        (uint256 x0, uint256 x1) = V.withdraw(shares, 0, 0, alice);
        vm.stopPrank();
        assertGt(_value(x0, x1), 795e6);
    }

    /// Random days: trades, moves of the price, gifts, deposits by others, claims. At the end the shares that are gone are never worth
    /// more than the fees the vault itself has counted for them.
    /// forge-config: default.fuzz.runs = 12
    function testFuzz_real_only_fees_ever_leave(uint256 seed) public {
        vm.mockCall(ICheck(V.oracle()).inner(), bytes(""), abi.encode(uint160(0)));
        (LiveBox box,) = _join(alice, 700);
        uint256 all;
        for (uint256 i; i < 14; i++) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            uint256 what = seed % 5;
            if (what == 0) _trades(1 + (seed >> 8) % 12);
            if (what == 1) _move(int256((seed >> 8) % 300) - 150);
            if (what == 2) {
                vm.deal(address(this), 1 ether);
                (bool ok,) = address(V).call{value: (seed >> 8) % 0.5 ether}("");
                assertTrue(ok);
            }
            if (what == 3) _join(makeAddr(vm.toString(seed)), 20 + (seed >> 8) % 60);
            _fresh();
            if (what == 4) _trades(3);
            V.compound();
            (uint256 e0, uint256 e1) = V.incomeOf(address(box));
            uint256 due = _value(e0, e1);
            uint256 before = V.balanceOf(address(box));
            uint256 worthBefore = _worth(before);
            vm.prank(bot);
            try box.collect(0) returns (uint256 n) {
                all += n;
                assertLe(n, due * 1001 / 1000 + 5); // never more than the fees
                assertLe(worthBefore, _worth(V.balanceOf(address(box))) + due * 1001 / 1000 + 5);
            } catch {
                assertEq(V.balanceOf(address(box)), before);
            }
            assertEq(IERC20(USDC).balanceOf(box.road()), all);
        }
        assertGt(all, 0);
    }

    receive() external payable {}
}
