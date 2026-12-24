// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {PactolusVaultCL, PactolusVaultCLBase, PactolusVaultCLModule} from "../../src/cl/PactolusVaultCL.sol";
import {PactolusFactoryCL} from "../../src/cl/PactolusFactoryCL.sol";
import {PactolusRewardSeller, IVaultCL} from "../../src/cl/PactolusRewardSeller.sol";
import {IRamsesV3Pool, IRamsesV3Factory} from "../../src/cl/IRamsesV3.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {PactolusMathCL} from "../../src/cl/PactolusMathCL.sol";
import {CLMath} from "./CLMath.sol";
import {TickMath} from "../../src/lib/TickMath.sol";
import {FullMath} from "../../src/lib/FullMath.sol";
import {IERC20} from "../../src/interfaces/IUniswapV3.sol";

/// from the build output, so that each test contract does not carry the whole vault
function implCL() returns (PactolusVaultCL) {
    Vm c = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address math = c.deployCode("PactolusMathCL.sol:PactolusMathCL");
    address m = c.deployCode("PactolusVaultCL.sol:PactolusVaultCLModule", abi.encode(math));
    return PactolusVaultCL(payable(c.deployCode("PactolusVaultCL.sol:PactolusVaultCL", abi.encode(math, m))));
}

/// maxDeviationBps of the vaults under test: CL_BAND=150 (as if not set) or CL_BAND=300, every test has to pass with both
function bandCL() view returns (uint16) {
    return uint16(Vm(address(uint160(uint256(keccak256("hevm cheat code"))))).envOr("CL_BAND", uint256(150)));
}

/// ticks of the base range of the vaults under test: CL_WIDTH=1200 (as if not set, about 6% to each side), CL_WIDTH=3000 (about 15%) or CL_WIDTH=10000 (39% down, 65% up)
function widthCL() view returns (int24) {
    return int24(int256(Vm(address(uint160(uint256(keccak256("hevm cheat code"))))).envOr("CL_WIDTH", uint256(1200))));
}

/// a rise of the price, in bps, that just takes the pool from the middle to where the base may be moved: 15% of the width from its edge
function edgeBpsCL() view returns (uint256) {
    uint256 r = TickMath.getSqrtPriceAtTick(widthCL() / 2 - widthCL() * 15 / 100 + 1);
    return FullMath.mulDivRoundingUp(r * r, 10_000, 1 << 192) - 10_000 + 1;
}

/// a price check that agrees with everything, for the tests of all the rest (the real one: VaultCLCheck.t.sol)
contract OpenCheck { function check(uint160) external pure returns (uint160) { return 0; } }

interface IGrow { function increaseObservationCardinalityNext(uint16) external; }
interface IVoterT { function addAuthorizedClaimer(address) external; }
interface IGaugeT {
    function syncCache() external;
    function periodEarned(uint256, address, address, uint256, int24, int24) external view returns (uint256);
    function notifyRewardAmount(address token, uint256 amount) external;
}

/// swaps, provides outside liquidity, deposits and withdraws; holds plenty of both tokens
contract Trader {
    IRamsesV3Pool public immutable pool;
    address immutable t0;
    address immutable t1;
    constructor(IRamsesV3Pool p) { (pool, t0, t1) = (p, p.token0(), p.token1()); }
    receive() external payable {}
    function price() public view returns (uint160 sp) { (sp,,,,,,) = pool.slot0(); }
    function pushTo(uint160 target) external {
        uint160 sp = price();
        if (sp != target) pool.swap(address(this), target < sp, 1e40, target, "");
    }
    function swap(bool z, uint256 amt) external {
        pool.swap(address(this), z, int256(amt), z ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1, "");
    }
    function uniswapV3SwapCallback(int256 a, int256 b, bytes calldata) external {
        if (a > 0) IERC20(t0).transfer(msg.sender, uint256(a));
        if (b > 0) IERC20(t1).transfer(msg.sender, uint256(b));
    }
    function bals() external view returns (uint256, uint256) { return (IERC20(t0).balanceOf(address(this)), IERC20(t1).balanceOf(address(this))); }
    function dep(PactolusVaultCL v, uint256 a0, uint256 a1) public returns (uint256 s) {
        IERC20(t0).approve(address(v), a0);
        IERC20(t1).approve(address(v), a1);
        (s,,) = v.deposit(a0, a1, 0, address(this));
    }
    function wd(PactolusVaultCL v, uint256 s) public returns (uint256 a, uint256 b) { return v.withdraw(s, 0, 0, address(this), false); }
}

abstract contract CLBase is Test {
    IRamsesV3Factory constant RF = IRamsesV3Factory(0x29cd8852FF040CfE74fb20277A121eD1293AFb41);
    IRamsesV3Pool constant POOL = IRamsesV3Pool(0xD329b88BA62483918c3F6c9421178345cF9EEBc2);
    IRamsesV3Pool constant RAMPOOL = IRamsesV3Pool(0x37A8FC0ff1De124CA3522F7392C9E5eA725c9079);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address constant RAM = 0x2ea9E66Adb86b0Ed71f79ab2e81a31147eDc3215;
    address constant VOTER = 0x136d9D100A7e0363fd521b483F5FaE2B94d8fA09;
    address constant GAUGE = 0x598F783BF6E36Ce15B0d1cEb087C82b2e7b2b217;
    address constant HUB = 0x002233Da1C54E3ABbF98b58B18C2b0DC29885b89;

    address owner = makeAddr("owner");
    address keeper = makeAddr("keeper");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    OpenCheck open;
    PactolusFactoryCL fac;
    PactolusVaultCL v;
    PactolusVaultCLModule m; // the same address, for the functions in the module
    Trader tr;
    uint160 P; // market price at the start
    uint16 immutable BAND = bandCL();

    function setUp() public virtual {
        vm.createSelectFork("https://rpc.elysium.kinetiq.xyz", vm.envOr("CL_FORK_BLOCK", uint256(28900000))); // one block, so runs repeat
        open = new OpenCheck();
        fac = new PactolusFactoryCL(RF, WHYPE, address(implCL()), address(open), owner, 1 days);
        vm.prank(owner);
        fac.proposePool(address(POOL));
        skip_(1 days);
        P = sp();
        vm.startPrank(owner);
        fac.applyPool(address(POOL));
        v = fac.createVault(init(P));
        vm.stopPrank();
        m = PactolusVaultCLModule(address(v));
        tr = trader();
        for (uint256 i; i < 2; i++) {
            address u = i == 0 ? alice : bob;
            deal(USDC, u, 1_000_000e6); deal(WHYPE, u, 20_000e18); vm.deal(u, 20_000e18);
            vm.startPrank(u);
            IERC20(USDC).approve(address(v), type(uint256).max);
            IERC20(WHYPE).approve(address(v), type(uint256).max);
            vm.stopPrank();
        }
        vm.label(address(v), "vault"); vm.label(address(POOL), "pool"); vm.label(GAUGE, "gauge");
    }

    function init(uint160 seed) internal view returns (PactolusVaultCLBase.Init memory) {
        return PactolusVaultCLBase.Init(POOL, WHYPE, widthCL(), owner, keeper, treasury, 1000, 3000e18, 1 days, BAND, seed, address(open), "Pactolus HYPE-USDC (Ramses)", "pHYPE-USDC-R");
    }
    function trader() internal virtual returns (Trader t) {
        t = new Trader(POOL);
        deal(USDC, address(t), 100_000_000e6); deal(WHYPE, address(t), 2_000_000e18);
    }
    function sp() internal view returns (uint160 s) { (s,,,,,,) = POOL.slot0(); }
    function skip_(uint256 s) internal { vm.warp(vm.getBlockTimestamp() + s); vm.roll(vm.getBlockNumber() + s * 6); }
    function val(uint256 a0, uint256 a1, uint160 p) internal pure returns (uint256) { return CLMath.in1(a0, p) + a1; }
    /// USDC amount worth `hype` wei at the pool price
    function usdc(uint256 hype) internal view returns (uint256) { return hype * 1e6 / CLMath.in1(1e6, sp()); }
    function nav(uint160 p) internal view returns (uint256) { (uint256 a, uint256 b) = v.getTotalAmounts(); return val(a, b, p); }
    function traderNav(Trader t, uint160 p) internal view returns (uint256) { (uint256 a, uint256 b) = t.bals(); return val(a, b, p); }
    function shift(uint160 p, uint256 bps, bool down) internal pure returns (uint160) { return CLMath.shift(p, bps, down); }

    /// the closest price to `want` the vault takes as its next reference
    function next(uint160 want) internal view returns (uint160 x) {
        uint160 r = v.refSqrtPriceX96(); uint160 s = sp();
        (uint160 lo, uint160 hi) = r < s ? (r, s) : (s, r);
        x = want < lo ? lo : want > hi ? hi : want;
        uint160 a = shift(r, 49, true); uint160 b = shift(r, 49, false);
        x = x < a ? a : x > b ? b : x;
    }
    /// one honest post toward `p`, waiting for the interval if needed
    function post(uint160 p) internal {
        uint256 at = v.refUpdatedAt() + 2 minutes;
        if (vm.getBlockTimestamp() < at) skip_(at - vm.getBlockTimestamp());
        uint160 x = next(p);
        vm.prank(keeper); v.postReferencePrice(x);
    }
    function dep(address u, uint256 a0, uint256 a1) internal returns (uint256 s) { vm.prank(u); (s,,) = v.deposit(a0, a1, 0, u); }
    function depBalanced(address u, uint256 hype) internal returns (uint256 s) { return dep(u, usdc(hype), hype); }
    function wd(address u, uint256 s) internal returns (uint256 a, uint256 b) { vm.prank(u); (a, b) = v.withdraw(s, 0, 0, u, false); }

    /// honest keeper of the kind the design asks for: posts `market` (from outside the pool) when the contract takes it
    function keeperFollows(uint160 market, uint256 time) internal {
        for (uint256 t; t < time; t += 150) {
            skip_(150);
            uint160 x = next(market);
            vm.prank(keeper);
            try v.postReferencePrice(x) {} catch {}
        }
    }
    /// the worst honest keeper: believes the pool alone
    function gullibleKeeperFollows(uint256 time) internal {
        for (uint256 t; t < time; t += 150) {
            skip_(150);
            uint160 x = next(v.twapSqrtPrice());
            vm.prank(keeper);
            try v.postReferencePrice(x) {} catch {}
        }
    }
    function change(PactolusVaultCLBase.Change what, bytes memory data) internal {
        vm.prank(owner); m.queue(what, data);
        skip_(1 days);
        vm.prank(owner); m.execute(what, data);
    }
    /// Price history of the reward market: anyone may extend it; it counts from the next swap that moves the price. Short here (a slot is
    /// a request to the node), with the full length reported while a seller is created; InvariantCL grows it in full.
    function growHistory() internal {
        IGrow(address(RAMPOOL)).increaseObservationCardinalityNext(40);
        Trader x = new Trader(RAMPOOL);
        deal(RAMPOOL.token0(), address(x), 1e24); deal(RAMPOOL.token1(), address(x), 1e24);
        uint160 r = x.price(); skip_(1);
        x.pushTo(shift(r, 5, true)); x.pushTo(r); // an entry is written when the tick changes
        (,,, uint16 n,,,) = RAMPOOL.slot0();
        assertEq(n, 40);
    }
    function newSeller(IRamsesV3Pool p, address token, uint160 seed) public returns (PactolusRewardSeller s) {
        (uint160 r, int24 t, uint16 i,,, uint24 fp, bool u) = p.slot0();
        vm.mockCall(address(p), abi.encodeWithSelector(IRamsesV3Pool.slot0.selector), abi.encode(r, t, i, uint16(1801), uint16(1801), fp, u));
        s = new PactolusRewardSeller(IVaultCL(address(v)), RF, p, token, seed, 25_000);
        vm.clearMockedCalls();
    }
    /// the gauge pays week by week, and a week that has not come yet has no rewards: begin one here and pay in for it, so that
    /// nothing depends on the hour of the week of the block the tests run at
    function newRewardWeek() internal {
        skip_(1 weeks - vm.getBlockTimestamp() % 1 weeks);
        address payer = makeAddr("payer"); deal(RAM, payer, 60_000e18);
        vm.startPrank(payer); IERC20(RAM).approve(GAUGE, type(uint256).max); IGaugeT(GAUGE).notifyRewardAmount(RAM, 60_000e18); vm.stopPrank();
    }
    function setUpRewards(bool authorise) internal returns (PactolusRewardSeller s) {
        newRewardWeek();
        growHistory();
        (uint160 r,,,,,,) = RAMPOOL.slot0();
        s = newSeller(RAMPOOL, RAM, r);
        change(PactolusVaultCLBase.Change.Rewards, abi.encode(GAUGE, RAM, address(s)));
        if (authorise) authoriseVault();
    }
    function authoriseVault() internal {
        vm.prank(HUB);
        IVoterT(VOTER).addAuthorizedClaimer(address(v));
        IGaugeT(GAUGE).syncCache();
    }
}
