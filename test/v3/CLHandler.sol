// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {PactolusVaultCL, PactolusVaultCLBase, PactolusVaultCLModule} from "../../src/cl/PactolusVaultCL.sol";
import {bandCL, widthCL, implCL} from "./CLBase.sol";
import {IRamsesV3Pool} from "../../src/cl/IRamsesV3.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {FullMath} from "../../src/lib/FullMath.sol";

interface IVmCL { function warp(uint256) external; function etch(address, bytes calldata) external; function prank(address) external; }
interface IPoolAdminCL { function initialize(uint160) external; function setFee(uint24) external; function increaseObservationCardinalityNext(uint16) external; }

contract PlainTokenCL {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    function mint(address a, uint256 v) external { balanceOf[a] += v; }
    function approve(address s, uint256 v) external returns (bool) { allowance[msg.sender][s] = v; return true; }
    function transfer(address t, uint256 v) external returns (bool) { balanceOf[msg.sender] -= v; balanceOf[t] += v; return true; }
    function transferFrom(address f, address t, uint256 v) external returns (bool) {
        allowance[f][msg.sender] -= v; balanceOf[f] -= v; balanceOf[t] += v; return true;
    }
}

contract HolderCL {
    PactolusVaultCL immutable v;
    constructor(PactolusVaultCL _v, PlainTokenCL a, PlainTokenCL b) {
        v = _v; a.approve(address(_v), type(uint256).max); b.approve(address(_v), type(uint256).max);
    }
    function deposit(uint256 a0, uint256 a1) external { v.deposit(a0, a1, 0, address(this)); }
    function withdraw(uint256 s) external { v.withdraw(s, 0, 0, address(this), false); }
    function withdrawOne(uint256 s, bool pay1) external returns (uint256, uint256) { return PactolusVaultCLModule(address(v)).withdrawOne(s, pay1, 0, address(this), false); }
    function claim(bool one) external returns (uint256) { return PactolusVaultCLModule(address(v)).claimHeld(one, address(this), false); }
    function send(address to, uint256 s) external { v.transfer(to, s); }
}

/// Random users, a trader, a keeper that follows the pool, a pool admin that changes fees, around one CL vault on the
/// live pool code. Every action checks what must hold for the people already in the vault; `broken` names the first
/// rule that did not.
contract CLHandler {
    uint256 immutable band = bandCL();
    IVmCL constant W = IVmCL(address(uint160(uint256(keccak256("hevm cheat code")))));
    IRamsesV3Pool constant POOL = IRamsesV3Pool(0xD329b88BA62483918c3F6c9421178345cF9EEBc2);
    address constant RF = 0x29cd8852FF040CfE74fb20277A121eD1293AFb41;
    uint256 constant Q96 = 1 << 96;

    PactolusVaultCL public v;
    PlainTokenCL constant x = PlainTokenCL(0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65);
    PlainTokenCL constant y = PlainTokenCL(0xbA876237B0F021A6c6D852d6c26E107997cC5E81);
    HolderCL[3] public h;
    string public broken;
    uint256 public deposits; uint256 public refused; uint256 public withdrawals; uint256 public rebalances; uint256 public redeploys; uint256 public posts;
    uint256 now_;

    constructor() {
        now_ = 1_800_000_000; W.warp(now_);
        bytes memory code = address(new PlainTokenCL()).code;
        W.etch(address(x), code); W.etch(address(y), code);
        IPoolAdminCL(address(POOL)).initialize(uint160(Q96));
        W.prank(RF); IPoolAdminCL(address(POOL)).setFee(3000);
        IPoolAdminCL(address(POOL)).increaseObservationCardinalityNext(1801);
        x.mint(address(this), 1e36); y.mint(address(this), 1e36);
        address impl = address(implCL()); address c;
        assembly {
            mstore(0x00, or(shr(0xe8, shl(0x60, impl)), 0x3d602d80600a3d3981f3363d3d373d3d3d363d73000000))
            mstore(0x20, or(shl(0x78, impl), 0x5af43d82803e903d91602b57fd5bf3))
            c := create(0, 0x09, 0x37)
        }
        v = PactolusVaultCL(payable(c));
        v.initialize(PactolusVaultCLBase.Init(POOL, address(1), widthCL(), address(this), address(this), address(0xFEE), 1000,
            type(uint128).max, 1 days, bandCL(), uint160(Q96), address(0), "a", "b"));
        for (uint256 i; i < 3; i++) { h[i] = new HolderCL(v, x, y); x.mint(address(h[i]), 1e30); y.mint(address(h[i]), 1e30); }
    }

    function start() external {
        require(v.totalSupply() == 0);
        POOL.mint(address(this), 0, -887200, 887200, 500e18, "");
        _wait(1); trade(1, false); _wait(1801); settle(); // history for the average
        h[0].deposit(100e18, 100e18);
    }

    // ---------------------------------------------------------------- actions
    function deposit(uint8 who, uint256 a0, uint256 a1) public {
        v_compoundQuiet();
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        uint256 s0 = v.totalSupply(); uint160[4] memory p = _prices();
        try h[who % 3].deposit(a0 % (2 * t0 + 1e15), a1 % (2 * t1 + 1e15)) {
            deposits++;
            (uint256 n0, uint256 n1) = v.getTotalAmounts(); uint256 s1 = v.totalSupply();
            for (uint256 i; i < 4 && s0 > 1e6; i++) _need(_perShare(n0, n1, s1, p[i]) + _dust(s1, p[i]) >= _perShare(t0, t1, s0, p[i]), "deposit diluted the holders");
        } catch { refused++; }
    }

    function depositInRatio(uint8 who, uint16 part) public {
        v_compoundQuiet();
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        if (_settled() && v.totalSupply() > 1e12) {
            try h[who % 3].deposit(t0 * (part % 1000 + 1) / 1000, t1 * (part % 1000 + 1) / 1000) { deposits++; }
            catch { _need(false, "a deposit in the vault's ratio was refused"); }
        }
    }

    function withdraw(uint8 who, uint16 part) public {
        uint256 bal = v.balanceOf(address(h[who % 3])); uint256 s = bal * (part % 1001) / 1000;
        if (s == 0) return;
        (uint256 t0, uint256 t1) = _withFees(); uint256 s0 = v.totalSupply(); uint160[4] memory p = _prices();
        try h[who % 3].withdraw(s) {
            withdrawals++;
            (uint256 n0, uint256 n1) = _withFees(); uint256 s1 = v.totalSupply();
            for (uint256 i; i < 4 && s1 > 1e6; i++) _need(_perShare(n0, n1, s1, p[i]) + _dust(s1, p[i]) >= _perShare(t0, t1, s0, p[i]), "withdraw cost the others");
        } catch { _need(false, "withdraw reverted"); }
    }

    struct Range { uint256 index; int24 l; int24 u; }
    Range[] ranges; mapping(bytes32 => bool) known; uint256 public rescues; uint256 public claims;
    function _know(uint256 i, int24 l, int24 u) internal { bytes32 k = _key(i, l, u); if (l < u && !known[k]) { known[k] = true; ranges.push(Range(i, l, u)); } }
    function _key(uint256 i, int24 l, int24 u) internal view returns (bytes32) { return keccak256(abi.encodePacked(address(v), i, l, u)); }

    /// leaving with one token only, the other one is booked
    function withdrawOne(uint8 who, uint16 part, bool pay1) public {
        uint256 bal = v.balanceOf(address(h[who % 3])); uint256 s = bal * (part % 1001) / 1000;
        if (s == 0) return;
        _know(0, v.lower(), v.upper()); _know(1, v.limitLower(), v.limitUpper());
        (uint256 t0, uint256 t1) = _withFees(); uint256 s0 = v.totalSupply(); uint160[4] memory p = _prices(); (uint256 c0, uint256 c1) = v.getTotalAmounts();
        try h[who % 3].withdrawOne(s, pay1) returns (uint256 paid, uint256 booked) {
            rescues++;
            _need((pay1 ? booked : paid) <= FullMath.mulDivRoundingUp(t0, s, s0) + 4 && (pay1 ? paid : booked) <= FullMath.mulDivRoundingUp(t1, s, s0) + 4, "one token: more than the share");
            (uint256 n0, uint256 n1) = _withFees(); uint256 s1 = v.totalSupply();
            for (uint256 i; i < 4 && s1 > 1e6; i++) {
                _need(_perShare(n0, n1, s1, p[i]) + _dust(s1, p[i]) >= _perShare(t0, t1, s0, p[i]), "one token: cost the others");
                // they keep the fees of the booked token that were not collected yet, nothing else
                uint256 f = pay1 ? _val(t0 - c0 + 4, 0, p[i]) : t1 - c1 + 4;
                _need(_perShare(n0, n1, s1, p[i]) <= _perShare(t0, t1, s0, p[i]) + FullMath.mulDivRoundingUp(f, 1e18, s1) + _dust(s1, p[i]), "one token: the others gained");
            }
        } catch { _need(false, "withdrawOne reverted"); }
    }
    function claim(uint8 who, bool one, uint256 r) public {
        if (ranges.length > 0) { Range memory a = ranges[r % ranges.length]; try PactolusVaultCLModule(address(v)).fetchHeld(a.index, a.l, a.u, one) {} catch { _need(false, "fetchHeld reverted"); } }
        uint256 due = v.heldOf(address(h[who % 3]), one); if (due == 0 || (one ? v.held1() : v.held0()) == 0) return;
        (uint256 t0, uint256 t1) = _withFees(); PlainTokenCL t = one ? y : x; uint256 b = t.balanceOf(address(h[who % 3]));
        try h[who % 3].claim(one) returns (uint256 got) { claims++; _need(got <= due && t.balanceOf(address(h[who % 3])) == b + got, "claimed another amount"); } catch { _need(false, "claim reverted"); }
        (uint256 n0, uint256 n1) = _withFees(); _need(n0 == t0 && n1 == t1, "a claim changed the holders' part");
    }

    function trade(uint256 to, bool farther) public {
        (uint160 sp,) = v.sqrtPrice(); uint256 span = farther ? 2000 : 100; // sqrt bps
        uint256 t = uint256(sp) * (10_000 - span + to % (2 * span)) / 10_000;
        if (t < Q96 / 8) t = Q96 / 8; if (t > Q96 * 8) t = Q96 * 8;
        if (t != sp) POOL.swap(address(this), t < sp, 1e34, uint160(t), "");
    }

    /// time passes and the keeper follows the pool, `n` posts
    function follow(uint8 n) public {
        for (uint256 i; i <= n % 24; i++) {
            _wait(121); (uint160 sp,) = v.sqrtPrice(); uint160 r = v.refSqrtPriceX96();
            uint256 t = sp > r ? uint256(r) * 10_024 / 10_000 : uint256(r) * 9_976 / 10_000;
            if (sp > r ? t > sp : t < sp) t = sp;
            uint160 avg = v.twapSqrtPrice();
            try v.postReferencePrice(uint160(t)) {
                posts++;
                uint256 q = FullMath.mulDiv(t, 1e18, avg);
                _need((q > 1e18 - band * 0.53e14 && q < 1e18 + band * 0.53e14) || (r <= avg ? t >= r && t <= avg : t <= r && t >= avg), "reference left the average");
            } catch {}
        }
        _need(v.recentLowSqrtPriceX96() <= v.refSqrtPriceX96() && v.refSqrtPriceX96() <= v.recentHighSqrtPriceX96(), "reference outside its bounds");
    }

    function settle() public { for (uint256 i; i < 14 && !_settled(); i++) follow(23); }

    /// an ordinary market: the price drifts in small steps, the keeper follows and does its work
    function market(uint256 seed, uint8 steps) public {
        for (uint256 i; i <= steps % 12; i++) {
            trade(uint256(keccak256(abi.encode(seed, i))), false);
            follow(7);
            if (i % 3 == 2) rebalance();
            if (i % 3 == 1) redeploy();
            _wait(1200);
        }
        settle();
        _need(_settled(), "the keeper cannot reach the pool price");
    }

    function wait(uint16 s) public { _wait(s); }
    function rebalance() public { _move(true); }
    function redeploy() public { _move(false); }
    function compound() public { try v.compound() {} catch {} }
    function claimFees() public { v.claimFees(); }
    function transfer(uint8 a, uint8 b, uint16 part) public { h[a % 3].send(address(h[b % 3]), v.balanceOf(address(h[a % 3])) * (part % 1001) / 1000); }
    function donate(uint256 a, uint256 b) public { x.mint(address(v), a % 1e20); y.mint(address(v), b % 1e20); }
    function donateLiquidity(uint256 l) public { POOL.mint(address(v), l % 2, l % 2 == 0 ? v.lower() : v.lower() - 100, v.upper(), uint128(1 + l % 1e18), ""); }
    /// the pool's admin sets any swap fee it can
    function adminFee(uint24 f) public { W.prank(RF); IPoolAdminCL(address(POOL)).setFee(f % 900_001); }
    function setPaused(bool p) public { v.setPaused(p); if (p) { v.setPaused(false); } }

    // ---------------------------------------------------------------- rules that hold at any time
    function rules() public view returns (bool) {
        if (bytes(broken).length != 0) return false;
        uint256 s = v.balanceOf(address(0xdead)) + v.balanceOf(address(this));
        for (uint256 i; i < 3; i++) s += v.balanceOf(address(h[i]));
        return s == v.totalSupply() && v.oneSidedUsed() <= 0.2e18
            && x.balanceOf(address(v)) >= v.owed0() + v.held0() && y.balanceOf(address(v)) >= v.owed1() + v.held1() && booked();
    }
    /// all that is booked for holders is here or still in the pool, to the last unit
    function booked() public view returns (bool) {
        (uint256 a, uint256 b) = (v.held0(), v.held1());
        for (uint256 i; i < ranges.length; i++) {
            bytes32 k = _key(ranges[i].index, ranges[i].l, ranges[i].u); (uint128 w0, uint128 w1) = v.waiting(k); (,,, uint128 o0, uint128 o1) = POOL.positions(k);
            if (w0 > o0 || w1 > o1) return false;
            (a, b) = (a + w0, b + w1);
        }
        for (uint256 i; i < 3; i++) (a, b) = (a - v.heldOf(address(h[i]), false), b - v.heldOf(address(h[i]), true));
        return a == 0 && b == 0;
    }

    function everyoneLeaves() public returns (bool) {
        for (uint256 i; i < 3; i++) { uint256 b = v.balanceOf(address(h[i])); if (b > 0) h[i].withdraw(b); }
        PactolusVaultCLModule m = PactolusVaultCLModule(address(v));
        for (uint256 i; i < ranges.length; i++) { m.fetchHeld(ranges[i].index, ranges[i].l, ranges[i].u, false); m.fetchHeld(ranges[i].index, ranges[i].l, ranges[i].u, true); }
        for (uint256 i; i < 6; i++) if (v.heldOf(address(h[i / 2]), i % 2 == 1) > 0) h[i / 2].claim(i % 2 == 1);
        return v.totalSupply() == 1000 && v.held0() == 0 && v.held1() == 0;
    }

    // ---------------------------------------------------------------- internals
    /// what holders own including fees not collected yet: the pool is asked to write them down, then they are read
    function _withFees() internal returns (uint256 t0, uint256 t1) {
        (t0, t1) = v.getTotalAmounts();
        int24[2] memory l = [v.lower(), v.limitLower()]; int24[2] memory u = [v.upper(), v.limitUpper()];
        for (uint256 i; i < 2; i++) {
            if ((i == 0 ? v.positionLiquidity() : v.limitLiquidity()) == 0) continue;
            W.prank(address(v)); POOL.burn(i, l[i], u[i], 0);
            (,,, uint128 f0, uint128 f1) = POOL.positions(keccak256(abi.encodePacked(address(v), i, l[i], u[i])));
            (uint128 w0, uint128 w1) = v.waiting(_key(i, l[i], u[i])); (f0, f1) = (f0 - w0, f1 - w1);
            (t0, t1) = (t0 + f0 - uint256(f0) / 10, t1 + f1 - uint256(f1) / 10);
        }
        // the performance fee is rounded down per collection: at most one unit per position
    }
    /// fees not yet collected are not part of getTotalAmounts, so collect first where values are compared
    function v_compoundQuiet() internal { try v.compound() {} catch {} }
    function _move(bool swap) internal {
        (uint256 t0, uint256 t1) = v.getTotalAmounts(); (uint160 sp,) = v.sqrtPrice(); uint256 b = _val(t0, t1, sp);
        if (swap) { try v.rebalance() { rebalances++; } catch { return; } } else { try v.redeploy() { redeploys++; } catch { return; } }
        (t0, t1) = v.getTotalAmounts();
        _need(_val(t0, t1, sp) + 1e6 >= b * 985 / 1000, "a keeper move cost over 1.5%");
    }
    function _settled() internal view returns (bool) {
        (uint160 sp,) = v.sqrtPrice(); uint256 r = v.refSqrtPriceX96(); (uint32 age,,,,,,,) = v.params();
        return block.timestamp <= v.refUpdatedAt() + age && uint256(sp) * 1000 < r * 1006 && uint256(sp) * 1000 > r * 994
            && uint256(sp) * 10_000 < uint256(v.twapSqrtPrice()) * 10_074 && uint256(sp) * 10_000 > uint256(v.twapSqrtPrice()) * 9_926;
    }
    function _prices() internal view returns (uint160[4] memory p) {
        (p[0],) = v.sqrtPrice(); p[1] = v.refSqrtPriceX96(); p[2] = v.recentLowSqrtPriceX96(); p[3] = v.recentHighSqrtPriceX96();
    }
    function _perShare(uint256 a0, uint256 a1, uint256 s, uint160 p) internal pure returns (uint256) { return FullMath.mulDiv(_val(a0, a1, p) , 1e18, s) ; }
    /// pool rounding: two units of each token, per share (plus 1e6 for this check's own divisions)
    function _dust(uint256 s, uint160 p) internal pure returns (uint256) { return 1e6 + FullMath.mulDivRoundingUp(_val(2, 2, p) + 1, 1e18, s); }
    function _val(uint256 a0, uint256 a1, uint160 p) internal pure returns (uint256) { return FullMath.mulDiv(FullMath.mulDiv(a0, p, Q96), p, Q96) + a1; }
    function _wait(uint256 s) internal { now_ += s; W.warp(now_); }
    function _need(bool ok, string memory what) internal { if (!ok && bytes(broken).length == 0) broken = what; }

    function uniswapV3MintCallback(uint256 a, uint256 b, bytes calldata) external { x.transfer(msg.sender, a); y.transfer(msg.sender, b); }
    function uniswapV3SwapCallback(int256 a, int256 b, bytes calldata) external {
        if (a > 0) x.transfer(msg.sender, uint256(a));
        if (b > 0) y.transfer(msg.sender, uint256(b));
    }
}
