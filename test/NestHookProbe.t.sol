// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PoolKey, IPoolManager, IStateView, ModifyLiquidityParams} from "../src/interfaces/IUniswapV4.sol";
import {IUnlockCallback} from "../src/interfaces/IUniswapV4.sol";
import {TickMath} from "../src/lib/TickMath.sol";
import {Ex, IERC20y, IERC20z} from "./PactolusV8Fork.t.sol";

/// A plain contract LP: adds / removes liquidity straight on the PoolManager, the way a Pactolus vault does.
contract RawLp is IUnlockCallback {
    IPoolManager pm; PoolKey key;
    int256 public lastCaller0; int256 public lastCaller1; int256 public lastFees0; int256 public lastFees1;
    constructor(IPoolManager _pm, PoolKey memory k) { pm = _pm; key = k; }
    function modify(int24 lo, int24 hi, int256 liq) external {
        pm.unlock(abi.encode(lo, hi, liq));
    }
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (int24 lo, int24 hi, int256 liq) = abi.decode(data, (int24, int24, int256));
        (int256 c, int256 f) = pm.modifyLiquidity(key, ModifyLiquidityParams(lo, hi, liq, bytes32(0)), "");
        (lastCaller0, lastCaller1, lastFees0, lastFees1) = (int128(c >> 128), int128(c), int128(f >> 128), int128(f));
        _s(key.currency0, int128(c >> 128));
        _s(key.currency1, int128(c));
        return "";
    }
    function _s(address cur, int128 amt) internal {
        if (amt < 0) { pm.sync(cur); IERC20z(cur).transfer(address(pm), uint256(uint128(-amt))); pm.settle(); }
        else if (amt > 0) pm.take(cur, address(this), uint256(uint128(amt)));
    }
}

/// Probe: does Nest's Uniswap v4 hook (Elysium) let a contract LP, and does it take any cut on add / remove?
contract NestHookProbe is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant KHYPE = 0x248888D396A546A69A188f3Deb476964e581E9d0;

    function setUp() public { vm.createSelectFork(vm.rpcUrl("elysium")); }

    function _probe(string memory name, PoolKey memory key, int24 halfWidth, uint256 swap0, uint256 swap1) internal {
        bytes32 id = keccak256(abi.encode(key));
        (uint160 p, int24 tick,,) = SV.getSlot0(id);
        require(p != 0, "pool key wrong");
        int24 ts = key.tickSpacing;
        int24 c = tick / ts * ts; if (tick < 0 && c != tick) c -= ts;
        int24 lo = c - halfWidth; int24 hi = c + halfWidth;
        RawLp lp = new RawLp(PM, key);
        deal(key.currency0, address(lp), 1e30); deal(key.currency1, address(lp), 1e30);
        uint256 b0 = IERC20y(key.currency0).balanceOf(address(lp)); uint256 b1 = IERC20y(key.currency1).balanceOf(address(lp));
        uint128 poolL = SV.getLiquidity(id);
        int256 liq = int256(uint256(poolL) / 10 + 1e12);
        lp.modify(lo, hi, liq);
        console2.log("==", name);
        console2.log("add  caller0/1"); console2.logInt(lp.lastCaller0()); console2.logInt(lp.lastCaller1());
        // round trip without swaps: anything lost beyond 1-2 wei rounding = a hook cut
        lp.modify(lo, hi, -liq);
        console2.log("rm   caller0/1"); console2.logInt(lp.lastCaller0()); console2.logInt(lp.lastCaller1());
        uint256 a0 = IERC20y(key.currency0).balanceOf(address(lp)); uint256 a1 = IERC20y(key.currency1).balanceOf(address(lp));
        console2.log("round-trip loss0 (wei)", b0 - a0); console2.log("round-trip loss1 (wei)", b1 - a1);
        assertLe(b0 - a0, 2, "hook cut on token0"); assertLe(b1 - a1, 2, "hook cut on token1");

        // again with traffic in between: fees should come back on removal
        lp.modify(lo, hi, liq);
        Ex t = new Ex(PM, key);
        deal(key.currency0, address(t), 1e30); deal(key.currency1, address(t), 1e30);
        vm.warp(block.timestamp + 1 hours);
        for (uint256 i; i < 3; i++) { t.swap(true, swap0); vm.warp(block.timestamp + 10 minutes); t.swap(false, swap1); }
        vm.warp(block.timestamp + 1 days);
        (b0, b1) = (IERC20y(key.currency0).balanceOf(address(lp)), IERC20y(key.currency1).balanceOf(address(lp)));
        uint256[4] memory h = _hookBal(key);
        lp.modify(lo, hi, -liq);
        uint256[4] memory h2 = _hookBal(key);
        for (uint256 i; i < 4; i++) assertEq(h2[i], h[i], "hook gained tokens on our removal");
        console2.log("rm after swaps caller0/1"); console2.logInt(lp.lastCaller0()); console2.logInt(lp.lastCaller1());
        console2.log("           fees0/1"); console2.logInt(lp.lastFees0()); console2.logInt(lp.lastFees1());
        assertGt(lp.lastFees0() + lp.lastFees1(), 0, "LP earned fees");
        assertEq(lp.lastCaller0(), int256(IERC20y(key.currency0).balanceOf(address(lp)) - b0));
    }

    /// the hook's own tokens + its ERC-6909 claims inside the PoolManager: a cut would have to land in one of these
    function _hookBal(PoolKey memory key) internal view returns (uint256[4] memory b) {
        address hk = key.hooks;
        b[0] = IERC20y(key.currency0).balanceOf(hk);
        b[1] = IERC20y(key.currency1).balanceOf(hk);
        (, bytes memory r0) = address(PM).staticcall(abi.encodeWithSignature("balanceOf(address,uint256)", hk, uint256(uint160(key.currency0))));
        (, bytes memory r1) = address(PM).staticcall(abi.encodeWithSignature("balanceOf(address,uint256)", hk, uint256(uint160(key.currency1))));
        b[2] = abi.decode(r0, (uint256));
        b[3] = abi.decode(r1, (uint256));
    }

    function test_usdcWhype() public {
        _probe("USDC/WHYPE", PoolKey(USDC, WHYPE, 0x800000, 10, 0xBA9D1F542E82289aA658049Aaa8C575340D43DE3), 500, 20_000e6, 500e18);
    }

    function test_whypeKntq() public {
        _probe("WHYPE/KNTQ", PoolKey(WHYPE, KNTQ, 0x800000, 50, 0xd47020285b80Bb3f4a4BcbDf4f4D2891ba24BDe3), 1000, 300e18, 50_000e18);
    }

    function test_khypeWhype() public {
        _probe("kHYPE/WHYPE", PoolKey(KHYPE, WHYPE, 0x800000, 1, 0x8129bab872318a64B0e6212C6C491feED06C3de3), 20, 300e18, 300e18);
    }
}
