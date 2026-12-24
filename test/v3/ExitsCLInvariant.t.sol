// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import "./ExitsCLBase.sol";
import {PlainTokenCL, IPoolAdminCL} from "./CLHandler.sol";

interface IPoolFeeI { function setFee(uint24) external; }

/// random users, prices, pool fees and keeper actions around PactolusExitsCL; `broken` names the first rule that failed
contract ExitsCLHandler is Test {
    PactolusExitsCL immutable x; PactolusVaultCL immutable v; Trader immutable tr; IRamsesV3Pool immutable pool;
    address immutable keeper; address immutable owner; address[2] users; uint160 immutable p0;
    mapping(uint256 => uint256) public parked; mapping(uint256 => address) ownerOf;
    uint256 public fired; uint256 public placed; uint256 public cancelled; uint256 public feeWaits; uint256 public drives;
    string public broken;
    uint256 clock;

    constructor(PactolusExitsCL _x, PactolusVaultCL _v, Trader _t, address k, address o, address a, address b, uint256 c) {
        (x, v, tr, keeper, owner, users, clock) = (_x, _v, _t, k, o, [a, b], c); pool = _v.pool(); (p0,) = _v.sqrtPrice();
    }
    function _need(bool ok, string memory what) internal { if (!ok && bytes(broken).length == 0) broken = what; }
    function _sp() internal view returns (uint160 p) { (p,) = v.sqrtPrice(); }
    function _usd(uint256 a, uint256 b, uint160 p) internal pure returns (uint256) { return a + (b << 96) / p * (1 << 96) / p; }

    function place(uint256 who, uint256 s, uint256 off, bool lower, bool to1, uint256 cost, bool native) external {
        address u = users[who % 2]; uint256 b = v.balanceOf(u); if (b < 1e15) return;
        s = bound(s, b / 20 + 1, b); off = bound(off, 5, 200); uint256 r = v.refSqrtPriceX96();
        uint160 l = uint160(r * (lower ? 10_000 - off : 10_000 + off) / 10_000);
        vm.prank(u);
        try x.place(address(v), s, lower ? l : 0, lower ? 0 : l, to1, uint16(bound(cost, 16, 1000)), 0, 0, 5 minutes, native) returns (uint256 id) {
            parked[id] = s; ownerOf[id] = u; placed++; _need(v.balanceOf(u) == b - s, "place took something else");
        } catch {}
    }
    function cancel(uint256 id) public {
        uint256 n = x.orderCount(); if (n == 0) return; id %= n;
        address o = ownerOf[id]; uint256 b = v.balanceOf(o);
        vm.prank(o);
        try x.cancel(id) { _need(parked[id] > 0 && v.balanceOf(o) == b + parked[id], "cancel gave something else"); parked[id] = 0; cancelled++; }
        catch { _need(parked[id] == 0, "an open order could not be cancelled"); }
    }
    function update(uint256 id, uint256 off, bool lower, bool to1) external {
        uint256 n = x.orderCount(); if (n == 0) return; id %= n; if (parked[id] == 0) return;
        off = bound(off, 5, 200); uint256 r = v.refSqrtPriceX96(); uint160 l = uint160(r * (lower ? 10_000 - off : 10_000 + off) / 10_000);
        vm.prank(ownerOf[id]);
        try x.update(id, lower ? l : 0, lower ? 0 : l, to1, 200, 0, 0, 5 minutes, false) {} catch {}
    }
    function stranger(uint256 id, uint256 what) external {
        uint256 n = x.orderCount(); if (n == 0) return; id %= n; address w = address(0xBAD);
        vm.startPrank(w);
        if (what % 5 == 0) try x.cancel(id) { _need(false, "a stranger cancelled"); } catch {}
        if (what % 5 == 1) try x.arm(id) { _need(false, "a stranger armed"); } catch {}
        if (what % 5 == 2) try x.fire(id) { _need(false, "a stranger fired"); } catch {}
        if (what % 5 == 3) try x.follow(address(v)) {} catch {}
        if (what % 5 == 4) try x.disarm(id) { _need(false, "a stranger disarmed"); } catch {}
        vm.stopPrank();
    }
    function movePrice(uint256 to) external { tr.pushTo(uint160(uint256(p0) * bound(to, 9_700, 10_300) / 10_000)); }
    function poolFee(uint256 f, bool wild) external {
        vm.prank(pool.factory()); IPoolFeeI(address(pool)).setFee(uint24(wild ? bound(f, 0, 900_000) : 1450));
    }
    function deposit(uint256 who, uint256 part) external {
        address u = users[who % 2]; (uint256 a, uint256 b) = v.getTotalAmounts(); part = bound(part, 1, 50);
        vm.prank(u); try v.deposit(a * part / 100, b * part / 100, 0, u) {} catch {}
    }
    function withdraw(uint256 who, uint256 part) external {
        address u = users[who % 2]; uint256 s = v.balanceOf(u) * bound(part, 1, 60) / 100; if (s == 0) return;
        vm.prank(u); try v.withdraw(s, 0, 0, u, false) {} catch { _need(false, "a withdrawal failed"); }
    }
    function vaultMoves(uint256 what) external {
        if (what % 4 == 0) { vm.prank(keeper); try v.rebalance() {} catch {} }
        if (what % 4 == 1) { vm.prank(keeper); try v.redeploy() {} catch {} }
        if (what % 4 == 2) try v.compound() {} catch {}
        if (what % 4 == 3) { vm.prank(owner); v.setPaused(true); if (x.orderCount() > 0) _need(x.triggered(0) == 0, "triggered while paused"); vm.prank(owner); v.setPaused(false); }
    }
    function drive(uint256 id) external {
        uint256 n = x.orderCount(); if (n == 0) return; id %= n; if (parked[id] == 0) return;
        (,,, uint160 lo, uint160 hi,,,,,,,,,,) = x.orders(id); drives++;
        vm.prank(pool.factory()); IPoolFeeI(address(pool)).setFee(1450);
        tr.pushTo(lo != 0 ? uint160(uint256(lo) * 9_990 / 10_000) : uint160(uint256(hi) * 10_010 / 10_000));
        for (uint256 i; i < 6 && parked[id] != 0; i++) this.rounds(12);
    }
    function rounds(uint256 n) external {
        n = bound(n, 1, 12);
        for (uint256 i; i < n; i++) {
            clock += 121; vm.warp(clock);
            uint160 p = _sp(); uint256 r = v.refSqrtPriceX96(); (uint256 lo, uint256 hi) = (r * 9_976 / 10_000, r * 10_024 / 10_000);
            vm.prank(keeper); try v.postReferencePrice(p < lo ? uint160(lo) : p > hi ? uint160(hi) : p) {} catch {}
            if (x.openOrders(address(v)) == 0) continue;
            (uint160 m0, uint64 at) = x.marks(address(v)); uint256 m1 = x.follow(address(v));
            uint256 dt = clock - at > 600 ? 600 : clock - at; uint256 q = m1 > m0 ? m1 * 1e18 / m0 : uint256(m0) * 1e18 / m1;
            _need(q <= 1e18 + dt * 0.0766e18 / 3600 + 1e10, "the slow price moved too fast");
            for (uint256 id; id < x.orderCount(); id++) if (parked[id] != 0) _act(id);
        }
    }
    function _act(uint256 id) internal {
        vm.prank(keeper); try x.arm(id) {} catch {}
        (,,,,,,, uint64 armedAt,,,, uint32 n,, uint64 yes,) = x.orders(id);
        bool ready = armedAt != 0 && clock >= armedAt + 300;
        if (yes == 0) { vm.prank(keeper); try x.fire(id) { _need(false, "sold without the second key"); } catch {} }
        (uint256[] memory ids, uint32[] memory arms) = (new uint256[](1), new uint32[](1)); (ids[0], arms[0]) = (id, n);
        address c = x.confirmer(); vm.prank(c); x.confirm(ids, arms);
        _fire(id, ready);
    }
    function _fire(uint256 id, bool ready) internal {
        uint160 ref = v.refSqrtPriceX96(); (uint256 a, uint256 b) = v.getTotalAmounts(); uint256 worth = _usd(a, b, ref) * parked[id] / v.totalSupply();
        address o = ownerOf[id]; uint256 w0 = _wealth(o, ref); uint256 other = _wealth(o == users[0] ? users[1] : users[0], ref);
        (,,,,,, uint16 cost,,,,,,,,) = x.orders(id);
        vm.prank(keeper);
        try x.fire(id) {
            fired++; _need(ready, "sold before the delay");
            _need(_wealth(o, ref) + 1e3 >= w0 + worth - worth * cost / 10_000, "paid less than the limit allows");
            _need(_wealth(o == users[0] ? users[1] : users[0], ref) == other, "paid somebody else");
            parked[id] = 0;
        } catch (bytes memory r) { if (ready && bytes4(r) == PactolusExitsCL.TooLittleSold.selector) feeWaits++; }
    }
    function _wealth(address u, uint160 p) internal view returns (uint256) { return _usd(IERC20(v.token0()).balanceOf(u), IERC20(v.token1()).balanceOf(u) + u.balance, p); }
    function everyoneCancels() external { uint256 n = x.orderCount(); for (uint256 i; i < n; i++) if (parked[i] > 0) cancel(i); }
}

/// a plain wrapped native coin
contract WrappedCL is PlainTokenCL {
    function deposit() external payable { balanceOf[msg.sender] += msg.value; }
    function withdraw(uint256 a) external { balanceOf[msg.sender] -= a; (bool ok,) = msg.sender.call{value: a}(""); require(ok); }
}
contract SmallFactory {
    address[] public vaults; address public immutable wrappedNative;
    constructor(address w, address v) { wrappedNative = w; vaults.push(v); }
    function vaultCount() external view returns (uint256) { return vaults.length; }
}

/// On the live pool code and its libraries, without a fork: random runs would otherwise wait for the RPC.
contract ExitsCLInvariants is Test {
    IRamsesV3Pool constant POOL = IRamsesV3Pool(0xD329b88BA62483918c3F6c9421178345cF9EEBc2);
    address constant RF = 0x29cd8852FF040CfE74fb20277A121eD1293AFb41;
    PlainTokenCL constant T0 = PlainTokenCL(0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65);
    PlainTokenCL constant T1 = PlainTokenCL(0xbA876237B0F021A6c6D852d6c26E107997cC5E81);
    uint160 constant ONE = uint160(1 << 96);
    ExitsCLHandler h; PactolusExitsCL x; PactolusVaultCL v;

    function setUp() public {
        address[5] memory a = [RF, address(POOL), 0x154FBF94559c46C47C49E0b3C1bC1132D423927e, 0xDa5865c151F966Bfc8a2d3ddD79ca5Eb73A5a34c, 0x9401487aA2ee7e2A3AFEe84CbDC7c59217f564c5];
        for (uint256 i; i < 5; i++) vm.etch(a[i], vm.rpc(vm.rpcUrl("elysium"), "eth_getCode", string.concat('["', vm.toString(a[i]), '","latest"]')));
        vm.etch(address(T0), address(new PlainTokenCL()).code); vm.etch(address(T1), address(new WrappedCL()).code);
        vm.deal(address(T1), 1e30); vm.warp(1_800_000_000);
        IPoolAdminCL(address(POOL)).initialize(ONE);
        vm.prank(RF); IPoolAdminCL(address(POOL)).setFee(1450);
        IPoolAdminCL(address(POOL)).increaseObservationCardinalityNext(1801);
        (address keeper, address owner, address alice, address bob) = (makeAddr("keeper"), makeAddr("owner"), makeAddr("alice"), makeAddr("bob"));
        address impl = address(implCL()); address c;
        assembly {
            mstore(0x00, or(shr(0xe8, shl(0x60, impl)), 0x3d602d80600a3d3981f3363d3d373d3d3d363d73000000))
            mstore(0x20, or(shl(0x78, impl), 0x5af43d82803e903d91602b57fd5bf3))
            c := create(0, 0x09, 0x37)
        }
        v = PactolusVaultCL(payable(c));
        v.initialize(PactolusVaultCLBase.Init(POOL, address(T1), widthCL(), owner, keeper, makeAddr("fees"), 1000, type(uint128).max, 1 days, bandCL(), ONE, address(0), "a", "b"));
        x = new PactolusExitsCL(IFactoryForExits(address(new SmallFactory(address(T1), c))), new address[](0), new uint256[](0), makeAddr("confirmer"));
        Trader tr = new Trader(POOL);
        T0.mint(address(tr), 1e36); T1.mint(address(tr), 1e36); T0.mint(address(this), 1e30); T1.mint(address(this), 1e30);
        POOL.mint(address(this), 0, -887200, 887200, 5_000e18, "");
        skip(1); tr.pushTo(ONE + ONE / 5_000); skip(1801);
        address[2] memory u = [alice, bob];
        for (uint256 i; i < 2; i++) {
            T0.mint(u[i], 1e24); T1.mint(u[i], 1e24);
            vm.startPrank(u[i]); T0.approve(c, type(uint256).max); T1.approve(c, type(uint256).max); v.approve(address(x), type(uint256).max); vm.stopPrank();
            vm.prank(keeper); v.postReferencePrice(ONE + 1);
            vm.prank(u[i]); v.deposit(100e18, 100e18, 0, u[i]); skip(121);
        }
        h = new ExitsCLHandler(x, v, tr, keeper, owner, alice, bob, vm.getBlockTimestamp());
        targetContract(address(h));
        bytes4[] memory off = new bytes4[](1); off[0] = ExitsCLHandler.everyoneCancels.selector;
        excludeSelector(FuzzSelector(address(h), off));
    }
    function uniswapV3MintCallback(uint256 a, uint256 b, bytes calldata) external { T0.transfer(msg.sender, a); T1.transfer(msg.sender, b); }

    /// parked shares are always all there, counters match, nothing else stays in the contract
    /// forge-config: default.invariant.runs = 200
    /// forge-config: default.invariant.depth = 60
    function invariant_parkedSharesAreSafe() public view {
        assertEq(h.broken(), "");
        uint256 sum; uint256 open;
        for (uint256 i; i < x.orderCount(); i++) { (,, uint256 s,,,,,,,,,,,,) = x.orders(i); assertEq(s, h.parked(i)); sum += s; if (s > 0) open++; }
        assertEq(v.balanceOf(address(x)), sum);
        assertEq(x.openOrders(address(v)), open);
        assertEq(T0.balanceOf(address(x)), 0); assertEq(T1.balanceOf(address(x)), 0); assertEq(address(x).balance, 0);
    }
    function afterInvariant() public {
        console2.log("placed / fired / cancelled", h.placed(), h.fired(), h.cancelled()); console2.log("waited: too little could be sold", h.feeWaits());
        h.everyoneCancels();
        assertEq(h.broken(), ""); assertEq(v.balanceOf(address(x)), 0); assertEq(x.openOrders(address(v)), 0);
    }
}
