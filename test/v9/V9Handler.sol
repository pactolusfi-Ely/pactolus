// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {OpenCheck} from "./OpenCheck.sol";
import {PactolusVaultV9, PactolusVaultV9Module} from "../../src/PactolusVaultV9.sol";
import {PactolusFactoryV9} from "../../src/PactolusFactoryV9.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {PoolKey, IPoolManager, IStateView, IUnlockCallback, SwapParams, ModifyLiquidityParams} from "../../src/interfaces/IUniswapV4.sol";
import {TickMath} from "../../src/lib/TickMath.sol";
import {FullMath} from "../../src/lib/FullMath.sol";

interface IWarp { function warp(uint256) external; }
interface IPoolInit { function initialize(PoolKey memory, uint160) external returns (int24); }

contract PlainToken {
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    constructor(string memory s) { symbol = s; }
    function mint(address a, uint256 v) external { balanceOf[a] += v; totalSupply += v; }
    function approve(address s, uint256 v) external returns (bool) { allowance[msg.sender][s] = v; return true; }
    function transfer(address t, uint256 v) external returns (bool) { balanceOf[msg.sender] -= v; balanceOf[t] += v; return true; }
    function transferFrom(address f, address t, uint256 v) external returns (bool) {
        allowance[f][msg.sender] -= v; balanceOf[f] -= v; balanceOf[t] += v; return true;
    }
}

contract Holder {
    PactolusVaultV9 immutable v;
    constructor(PactolusVaultV9 _v, PlainToken a, PlainToken b) {
        v = _v; a.approve(address(_v), type(uint256).max); b.approve(address(_v), type(uint256).max);
    }
    function deposit(uint256 a0, uint256 a1) external { v.deposit(a0, a1, 0, address(this)); }
    function withdraw(uint256 s) external { v.withdraw(s, 0, 0, address(this)); }
    function income(bool on) external { PactolusVaultV9Module(payable(address(v))).setIncomeMode(on); }
    function claim() external { PactolusVaultV9Module(payable(address(v))).claimIncome(address(this), 0, 0); }
    function send(address to, uint256 s) external { v.transfer(to, s); }
}

/// Random users, a trader and a keeper that follows the pool, around one V9 vault. Every action checks what must hold
/// for the people already in the vault; `broken` names the first rule that did not.
contract V9Handler is IUnlockCallback {
    IWarp constant W = IWarp(address(uint160(uint256(keccak256("hevm cheat code")))));
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    uint256 constant Q96 = 1 << 96;

    PactolusVaultV9 public v;
    PlainToken public x;
    PlainToken public y;
    PoolKey key;
    Holder[3] public h;
    string public broken;
    uint256 public deposits; uint256 public refused; uint256 public withdrawals; uint256 public rebalances; uint256 public redeploys; uint256 public posts;
    uint256 now_;

    constructor() {
        now_ = block.timestamp;
        PlainToken a = new PlainToken("A"); PlainToken b = new PlainToken("B");
        (x, y) = address(a) < address(b) ? (a, b) : (b, a);
        PactolusFactoryV9 f = new PactolusFactoryV9(PM, SV, address(new PactolusVaultV9(address(new PactolusVaultV9Module()))), address(new PactolusMathV9(30)),
            address(this), address(this), address(0xFEE), 1000, 2500, type(uint256).max, 1 days, new address[](0), address(new OpenCheck()));
        key = PoolKey(address(x), address(y), 3000, 60, address(0));
        IPoolInit(address(PM)).initialize(key, uint160(Q96));
        x.mint(address(this), 1e36); y.mint(address(this), 1e36);
        v = PactolusVaultV9(payable(f.createVault(key, 1200)));
        for (uint256 i; i < 3; i++) { h[i] = new Holder(v, x, y); x.mint(address(h[i]), 1e30); y.mint(address(h[i]), 1e30); }
    }

    /// outside liquidity and the first deposit; separate because the pool calls back into this contract
    function start() external {
        require(v.totalSupply() == 0);
        PM.unlock(abi.encode(false, false, int256(500e18), uint160(0)));
        h[0].deposit(100e18, 100e18);
    }

    // ---------------------------------------------------------------- actions
    function deposit(uint8 who, uint256 a0, uint256 a1) public {
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        uint256 s0 = v.totalSupply(); uint160[4] memory p = _prices();
        try h[who % 3].deposit(a0 % (2 * t0 + 1e15), a1 % (2 * t1 + 1e15)) {
            deposits++;
            (uint256 n0, uint256 n1) = v.getTotalAmounts(); uint256 s1 = v.totalSupply();
            for (uint256 i; i < 4 && s0 > 1e6; i++) _need(_perShare(n0, n1, s1, p[i]) + _dust(s1, p[i]) >= _perShare(t0, t1, s0, p[i]), "deposit diluted the holders");
        } catch { refused++; }
    }

    function depositInRatio(uint8 who, uint16 part) public {
        (uint256 t0, uint256 t1) = v.getTotalAmounts();
        if (_settled() && v.totalSupply() > 1e12) {
            try h[who % 3].deposit(t0 * (part % 1000 + 1) / 1000, t1 * (part % 1000 + 1) / 1000) { deposits++; }
            catch { _need(false, "a deposit in the vault's ratio was refused"); }
        }
    }

    function withdraw(uint8 who, uint16 part) public {
        uint256 bal = v.balanceOf(address(h[who % 3])); uint256 s = bal * (part % 1001) / 1000;
        if (s == 0) return;
        (uint256 t0, uint256 t1) = v.getTotalAmounts(); uint256 s0 = v.totalSupply(); uint160[4] memory p = _prices();
        try h[who % 3].withdraw(s) {
            withdrawals++;
            (uint256 n0, uint256 n1) = v.getTotalAmounts(); uint256 s1 = v.totalSupply();
            for (uint256 i; i < 4 && s1 > 1e6; i++) _need(_perShare(n0, n1, s1, p[i]) + _dust(s1, p[i]) >= _perShare(t0, t1, s0, p[i]), "withdraw cost the others");
        } catch { _need(false, "withdraw reverted"); }
    }

    function trade(uint256 to, bool farther) public {
        (uint160 sp,) = v.sqrtPrice(); uint256 span = farther ? 2000 : 100; // sqrt bps
        uint256 t = uint256(sp) * (10_000 - span + to % (2 * span)) / 10_000;
        if (t < Q96 / 8) t = Q96 / 8; if (t > Q96 * 8) t = Q96 * 8;
        if (t != sp) PM.unlock(abi.encode(true, t < sp, int256(-1e34), uint160(t)));
    }

    /// time passes and the keeper follows the pool, `n` posts
    function follow(uint8 n) public {
        for (uint256 i; i <= n % 24; i++) {
            _wait(121); (uint160 sp,) = v.sqrtPrice(); uint160 r = v.refSqrtPriceX96();
            uint256 t = sp > r ? uint256(r) * 10_024 / 10_000 : uint256(r) * 9_976 / 10_000;
            if (sp > r ? t > sp : t < sp) t = sp;
            v.postReferencePrice(uint160(t)); posts++;
        }
        _need(v.recentLowSqrtPriceX96() <= v.refSqrtPriceX96() && v.refSqrtPriceX96() <= v.recentHighSqrtPriceX96(), "reference outside its bounds");
    }

    /// the keeper posts until its reference meets the pool
    function settle() public {
        for (uint256 i; i < 12 && !_settled(); i++) follow(23);
    }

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
    }

    function wait(uint16 s) public { _wait(s); }

    function rebalance() public { _move(true); }
    function redeploy() public { _move(false); }
    function compound() public { try v.compound() {} catch {} }

    function income(uint8 who, bool on) public { h[who % 3].income(on); }
    function claim(uint8 who) public { try h[who % 3].claim() {} catch {} }
    function transfer(uint8 a, uint8 b, uint16 part) public { h[a % 3].send(address(h[b % 3]), v.balanceOf(address(h[a % 3])) * (part % 1001) / 1000); }
    function donate(uint256 a, uint256 b) public { x.mint(address(v), a % 1e20); y.mint(address(v), b % 1e20); }

    // ---------------------------------------------------------------- rules that hold at any time
    function rules() public view returns (bool) {
        if (bytes(broken).length != 0) return false;
        uint256 s = v.balanceOf(address(0xdead)) + v.balanceOf(address(this));
        for (uint256 i; i < 3; i++) s += v.balanceOf(address(h[i]));
        return s == v.totalSupply() && v.oneSidedUsed() <= 0.2e18
            && x.balanceOf(address(v)) >= v.owed0() + v.creatorOwed0() && y.balanceOf(address(v)) >= v.owed1() + v.creatorOwed1();
    }

    /// everyone can leave, and what stays is dust
    function everyoneLeaves() public returns (bool) {
        for (uint256 i; i < 3; i++) { uint256 b = v.balanceOf(address(h[i])); if (b > 0) h[i].withdraw(b); }
        return v.totalSupply() == 1_000_000;
    }

    // ---------------------------------------------------------------- internals
    function _move(bool swap) internal {
        (uint256 t0, uint256 t1) = v.getTotalAmounts(); (uint160 sp,) = v.sqrtPrice(); uint256 b = _val(t0, t1, sp);
        if (swap) { try v.rebalance() { rebalances++; } catch { return; } } else { try v.redeploy() { redeploys++; } catch { return; } }
        (t0, t1) = v.getTotalAmounts();
        _need(_val(t0, t1, sp) + 1e6 >= b * 985 / 1000, "a keeper move cost over 1.5%");
    }
    function _settled() internal view returns (bool) {
        (uint160 sp,) = v.sqrtPrice(); uint256 r = v.refSqrtPriceX96();
        return block.timestamp <= v.refUpdatedAt() + v.maxRefAge() && uint256(sp) * 1000 < r * 1006 && uint256(sp) * 1000 > r * 994;
    }
    function _prices() internal view returns (uint160[4] memory p) {
        (p[0],) = v.sqrtPrice(); p[1] = v.refSqrtPriceX96(); p[2] = v.recentLowSqrtPriceX96(); p[3] = v.recentHighSqrtPriceX96();
    }
    /// value per share. Position amounts are read at the pool price, so this is only compared at an unchanged pool price.
    function _perShare(uint256 a0, uint256 a1, uint256 s, uint160 p) internal pure returns (uint256) { return FullMath.mulDiv(_val(a0, a1, p) , 1e18, s) ; }
    /// pool rounding: two units of each token, per share (plus 1e6 for this check's own divisions)
    function _dust(uint256 s, uint160 p) internal pure returns (uint256) { return 1e6 + FullMath.mulDivRoundingUp(_val(2, 2, p) + 1, 1e18, s); }
    function _val(uint256 a0, uint256 a1, uint160 p) internal pure returns (uint256) { return FullMath.mulDiv(FullMath.mulDiv(a0, p, Q96), p, Q96) + a1; }
    function _wait(uint256 s) internal { now_ += s; W.warp(now_); }
    function _need(bool ok, string memory what) internal { if (!ok && bytes(broken).length == 0) broken = what; }

    function unlockCallback(bytes calldata d) external returns (bytes memory) {
        (bool swap, bool z, int256 amt, uint160 lim) = abi.decode(d, (bool, bool, int256, uint160)); int256 dl;
        if (swap) dl = PM.swap(key, SwapParams(z, amt, lim), "");
        else (dl,) = PM.modifyLiquidity(key, ModifyLiquidityParams(-887220, 887220, amt, 0), "");
        _s(x, int128(dl >> 128)); _s(y, int128(dl));
        return "";
    }
    function _s(PlainToken t, int128 a) internal {
        if (a < 0) { PM.sync(address(t)); t.transfer(address(PM), uint128(-a)); PM.settle(); }
        else if (a > 0) PM.take(address(t), address(this), uint128(a));
    }
}
