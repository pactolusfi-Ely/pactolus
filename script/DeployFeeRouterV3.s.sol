// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PactolusFeeRouterV3} from "../src/PactolusFeeRouterV3.sol";
import {FullMath} from "../src/lib/FullMath.sol";
import {TickMath} from "../src/lib/TickMath.sol";
import {IPoolManager, IStateView, PoolKey} from "../src/interfaces/IUniswapV4.sol";

// Deploys PactolusFeeRouterV3 with V2's seven routes. maxSwap is kept small against each pool's depth:
// at most a tenth of what moves the pool by 1%. The script measures that and stops when it is not so.
// Staking stays the same contract. WHYPE needs no route: distribute() unwraps it.
// The first reference of a route is the pool's price at deployment, so every pool is compared with a price from outside
// first. Each price is given in dollars with the place it was read, "0.1962@hyperliquid", right before the deployment;
// the script stops when one is missing or more than 3% away.
// Many sites only repeat the price of the one pool that trades a token. For such a token write "@pool": comparing the
// pool with itself proves nothing, so the script says so and compares it with its own price over the last half hour
// instead (needs an RPC endpoint that answers for past blocks).
//   OWNER=0x.. USD_HYPE=64.10@hyperliquid USD_KNTQ=..@.. USD_ICE=..@pool USD_MONTRA=.. USD_HERMES=.. USD_EQTR=..
//   USD_EQTSLA=.. USD_WSPYX=..  forge script script/DeployFeeRouterV3.s.sol --rpc-url elysium
// The transaction is mined later than the checks above. So check what was really stored, with fresh prices, at once:
//   (same variables) forge script script/DeployFeeRouterV3.s.sol --sig "check(address)" 0xROUTER --rpc-url elysium
// A route that fails there has to be removed (removeRoute, instant) before its first sale, 12 hours after deployment.
interface ITickLiquidity { function getTickLiquidity(bytes32 id, int24 tick) external view returns (uint128 gross, int128 net); }
interface IDecimals { function decimals() external view returns (uint8); }

contract DeployFeeRouterV3 is Script {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);
    address constant STAKING = 0xcFBAC9C54005E0A9d548FD5a5F4bBB717c9FAC40;
    address constant USDC = 0xb47c4C8F73F009CC0C0d3f92B388d13E293F0B65;
    address constant KNTQ = 0xe45a355d9e9cAd2aD85F2d03E3eE3102A036acF0;
    address constant ICE = 0x49c08C6Bb912f512A467a2973FB93Cb2c91436dE;
    address constant MONTRA = 0x063F7Cc5339f92a5FD7BaF3D22233044FdA1F327;
    address constant HERMES = 0x1de6DC5e51967671Bbc85244A5cE29aeF141B7D9;
    address constant EQTR = 0xBf9bbdcCA34FF3EdF640ced2d78Cc1B02b2382a9;
    address constant EQTSLA = 0x7559191F12413d122493Fe43dE6d0B4544C6579F;
    address constant WSPYX = 0x437c847644ff22Cbcf0eA56896aA25504Aad93b4;
    address constant WHYPE = 0xbA876237B0F021A6c6D852d6c26E107997cC5E81;
    address constant MONTRA_HOOK = 0x6b1216A40B65c83e9c9e18a562C446697B8cf8EC;

    uint256 constant MAX_OFF_BPS = 300;
    mapping(address => uint256) public usd; // dollars per whole token, scaled by 1e18
    uint160[7] public recent; // checkRecent: middle price of the last half hour, for pools without a price from outside

    function run() external returns (PactolusFeeRouterV3 f) {
        address owner = vm.envAddress("OWNER");
        (string memory hype, string[7] memory prices, bool[7] memory samePool) = given();
        checkPrices(hype, prices);
        checkRecent(samePool);
        checkDepth();
        // the constructor checks the pools again when it really runs: somebody can move them after this simulation
        PactolusFeeRouterV3.RouteInit[] memory r = bounded(samePool);
        vm.startBroadcast();
        require(msg.sender == owner, "run as OWNER");
        f = new PactolusFeeRouterV3(PM, SV, STAKING, WHYPE, 0, owner, 3 days, r);
        vm.stopBroadcast();
        console2.log("feeRouterV3", address(f));
        checkStored(f);
        console2.log("NOW run check(address) on the deployed router: this was only the simulation");
    }

    /// after the deployment: the references that were really stored, against fresh prices from outside
    function check(address router) external {
        (string memory hype, string[7] memory prices, bool[7] memory samePool) = given();
        setPrices(hype, prices);
        for (uint256 i; i < 7; i++) if (samePool[i]) console2.log("no independent price, look at this one yourself:", routes()[i].tokenIn);
        checkStored(PactolusFeeRouterV3(payable(router)));
        checkDepth();
    }

    /// every maxSwap against its pool as it is now. Liquidity moves: run it again from time to time
    ///   forge script script/DeployFeeRouterV3.s.sol --sig "checkDepth()" --rpc-url elysium
    /// and replace a route whose pool became too thin
    function checkDepth() public view {
        PactolusFeeRouterV3.RouteInit[] memory r = routes();
        bool bad;
        for (uint256 i; i < 7; i++) {
            uint256 d = depth(r[i].key, r[i].tokenIn);
            console2.log("token, maxSwap, amount that moves its pool by 1%", r[i].tokenIn, r[i].maxSwap, d);
            if (r[i].maxSwap * 10 > d) { bad = true; console2.log("  maxSwap is TOO LARGE for this pool", r[i].tokenIn); }
        }
        require(!bad, "a maxSwap is more than a tenth of its pool's 1% depth");
    }

    /// amount of `tokenIn` that moves the pool by 1% at its liquidity of now, without the fee
    function depth(PoolKey memory k, address tokenIn) public view returns (uint256 amount) {
        bytes32 id = keccak256(abi.encode(k));
        (uint160 p, int24 tick,,) = SV.getSlot0(id);
        uint256 l = SV.getLiquidity(id);
        bool down = tokenIn == k.currency0;
        uint160 end = uint160(uint256(p) * (down ? 994_987 : 1_004_987) / 1e6);
        int24 t = tick / k.tickSpacing;
        if (tick < 0 && tick % k.tickSpacing != 0) t--;
        if (!down) t++;
        for (t *= k.tickSpacing; p != end; t += down ? -k.tickSpacing : k.tickSpacing) {
            uint160 to = TickMath.getSqrtPriceAtTick(t);
            if (down ? to < end : to > end) to = end;
            amount += down ? FullMath.mulDiv(FullMath.mulDiv(l, 1 << 96, to), p - to, p) : FullMath.mulDiv(l, to - p, 1 << 96);
            p = to;
            (, int128 net) = ITickLiquidity(address(SV)).getTickLiquidity(id, t);
            if (p != end) l = uint256(int256(l) + (down ? -int256(net) : int256(net)));
        }
    }

    /// the prices from the environment, and which of them come from the very pool they are meant to check
    function given() public view returns (string memory hype, string[7] memory prices, bool[7] memory samePool) {
        string[7] memory names = ["USD_KNTQ", "USD_ICE", "USD_MONTRA", "USD_HERMES", "USD_EQTR", "USD_EQTSLA", "USD_WSPYX"];
        bool same;
        (hype, same) = source("USD_HYPE", vm.envString("USD_HYPE"));
        require(!same, "USD_HYPE: needs a price from another market");
        for (uint256 i; i < 7; i++) (prices[i], samePool[i]) = source(names[i], vm.envString(names[i]));
    }

    // "0.19@place" -> "0.19", place is "pool"
    function source(string memory name, string memory text) public pure returns (string memory price, bool samePool) {
        string[] memory p = vm.split(text, "@");
        require(p.length == 2 && bytes(p[1]).length > 0, string.concat(name, ": write price@place"));
        price = p[0];
        samePool = keccak256(bytes(vm.toLowercase(p[1]))) == keccak256("pool");
        console2.log(samePool ? "price from the SAME pool, no independent check:" : "price from elsewhere:", name, text);
    }

    /// pools without a price from outside: now against the middle of five looks at the last half hour, at most
    /// 5% apart for a token of pace 100, 10% for one of pace 200
    function checkRecent(bool[7] memory which) public {
        PactolusFeeRouterV3.RouteInit[] memory r = routes();
        uint160[7] memory p;
        for (uint256 i; i < 7; i++) if (which[i]) (p[i],,,) = SV.getSlot0(keccak256(abi.encode(r[i].key)));
        uint256 here = vm.activeFork();
        uint256 n = vm.getBlockNumber();
        uint256[5] memory back = [uint256(1_000), 3_000, 5_000, 8_000, 12_000]; // blocks of about 0.15 s
        uint160[5][7] memory old;
        for (uint256 j; j < 5; j++) {
            vm.createSelectFork(vm.rpcUrl("elysium"), n - back[j]);
            for (uint256 i; i < 7; i++) if (which[i]) (old[i][j],,,) = SV.getSlot0(keccak256(abi.encode(r[i].key)));
        }
        vm.selectFork(here);
        for (uint256 i; i < 7; i++) {
            if (!which[i]) continue;
            recent[i] = middle(old[i]);
            uint256 off = apart(p[i], recent[i]);
            console2.log("token, bps between its pool now and in the last half hour", r[i].tokenIn, off);
            require(off <= 5 * uint256(r[i].stepBps), "a pool price just moved: look at it, or try again later");
        }
    }

    /// routes() with the pool prices each one may start from: MAX_OFF_BPS around the price from outside, or as far around
    /// the last half hour as checkRecent allows. After setPrices (and checkRecent for the pools in `samePool`).
    function bounded(bool[7] memory samePool) public view returns (PactolusFeeRouterV3.RouteInit[] memory r) {
        r = routes();
        for (uint256 i; i < 7; i++) {
            (r[i].minSqrtPriceX96, r[i].maxSqrtPriceX96) = samePool[i]
                ? around(FullMath.mulDiv(recent[i], recent[i], 1 << 64), 5 * uint256(r[i].stepBps))
                : around(outsideX128(r[i].key), MAX_OFF_BPS);
        }
    }

    /// for the owner, right before applyRoute: the two sqrt prices for a proposed route, from the dollar prices of the
    /// pool's two currencies on OTHER markets.
    ///   forge script script/DeployFeeRouterV3.s.sol --rpc-url elysium --sig "range(address,address,string,string)" ROUTER TOKEN USD0 USD1
    function range(address router, address tokenIn, string memory usd0, string memory usd1) external returns (uint160 lo, uint160 hi) {
        (PoolKey memory k,,,,, uint64 readyAt) = PactolusFeeRouterV3(payable(router)).pendingRoute(tokenIn);
        require(readyAt != 0, "no proposed route for this token");
        (usd[k.currency0], usd[k.currency1]) = (parse(usd0), parse(usd1));
        (lo, hi) = around(outsideX128(k), MAX_OFF_BPS);
        (uint160 p,,,) = SV.getSlot0(keccak256(abi.encode(k)));
        console2.log("applyRoute: minSqrtPriceX96, maxSqrtPriceX96", lo, hi);
        console2.log(p < lo || p > hi ? "the pool is OUTSIDE now, applyRoute would revert:" : "the pool is inside now:", p);
    }

    /// raw currency1 per raw currency0 by the prices from outside, times 2^128
    function outsideX128(PoolKey memory k) public view returns (uint256) {
        return FullMath.mulDiv(usd[k.currency0] * 10 ** dec(k.currency1), 1 << 128, usd[k.currency1] * 10 ** dec(k.currency0));
    }

    /// sqrt prices `bps` below and above a price that is given times 2^128
    function around(uint256 priceX128, uint256 bps) public pure returns (uint160, uint160) {
        return (uint160(root(priceX128 * (10_000 - bps) / 10_000) << 32), uint160(root(priceX128 * (10_000 + bps) / 10_000) << 32));
    }

    function root(uint256 y) internal pure returns (uint256 z) {
        z = y;
        uint256 x = y / 2 + 1;
        while (x < z) { z = x; x = (y / x + x) / 2; }
    }

    function middle(uint160[5] memory a) public pure returns (uint160) {
        for (uint256 i; i < 5; i++) for (uint256 j = i + 1; j < 5; j++) if (a[j] < a[i]) (a[i], a[j]) = (a[j], a[i]);
        return a[2];
    }

    /// price difference of two sqrt prices, bps
    function apart(uint256 a, uint256 b) public pure returns (uint256) {
        uint256 x = FullMath.mulDiv(a * 1e9 / b, a * 1e9 / b, 1e14);
        return x > 10_000 ? x - 10_000 : 10_000 - x;
    }

    /// everything the router stored for its routes, and its references against the outside prices
    function checkStored(PactolusFeeRouterV3 f) public view {
        PactolusFeeRouterV3.RouteInit[] memory r = routes();
        require(f.getRoutedTokens().length == 7, "stored: other number of routes");
        require(address(f.poolManager()) == address(PM) && address(f.stateView()) == address(SV) && address(f.staking()) == STAKING
            && f.whype() == WHYPE && f.usdc() == USDC && f.tipBps() == 0 && f.timelockDelay() == 3 days, "stored: other settings");
        bool bad;
        for (uint256 i; i < 7; i++) {
            require(keccak256(abi.encode(f.routeKey(r[i].tokenIn))) == keccak256(abi.encode(r[i].key)), "stored: other pool");
            (,,,, uint160 ref,,,, uint256 maxSwap,, uint24 maxFee,, uint16 step) = f.routes(r[i].tokenIn);
            require(maxSwap == r[i].maxSwap && maxFee == r[i].maxFee && step == r[i].stepBps, "stored: other route settings");
            uint256 off = offAt(r[i], ref);
            console2.log("token, bps between its stored reference and the given price", r[i].tokenIn, off);
            if (off > MAX_OFF_BPS) { bad = true; console2.log("  REMOVE THIS ROUTE (removeRoute) before its first sale", r[i].tokenIn); }
        }
        require(!bad, "a stored reference does not match the price from outside");
    }

    /// `prices` in the order of routes()
    function setPrices(string memory hype, string[7] memory prices) public {
        PactolusFeeRouterV3.RouteInit[] memory r = routes();
        usd[USDC] = 1e18;
        usd[address(0)] = parse(hype);
        for (uint256 i; i < 7; i++) usd[r[i].tokenIn] = parse(prices[i]);
    }

    function checkPrices(string memory hype, string[7] memory prices) public {
        PactolusFeeRouterV3.RouteInit[] memory r = routes();
        setPrices(hype, prices);
        for (uint256 i; i < 7; i++) {
            uint256 off = offBps(r[i]);
            console2.log("token, bps between its pool and the given price", r[i].tokenIn, off);
            require(off <= MAX_OFF_BPS, "a pool price does not match the price from outside");
        }
    }

    /// how far the pool of a route is from the ratio of the two outside prices
    function offBps(PactolusFeeRouterV3.RouteInit memory r) public view returns (uint256) {
        (uint160 p,,,) = SV.getSlot0(keccak256(abi.encode(r.key)));
        return offAt(r, p);
    }

    function offAt(PactolusFeeRouterV3.RouteInit memory r, uint160 p) public view returns (uint256) {
        uint256 q = 1 << 96;
        // whole currency1 per whole currency0, scaled by 1e18
        uint256 pool = FullMath.mulDiv(FullMath.mulDiv(p, p, q), 1e18 * 10 ** dec(r.key.currency0), q * 10 ** dec(r.key.currency1));
        uint256 outside = usd[r.key.currency0] * 1e18 / usd[r.key.currency1];
        return (pool > outside ? pool - outside : outside - pool) * 10_000 / outside;
    }

    function dec(address t) internal view returns (uint256) { return t == address(0) ? 18 : IDecimals(t).decimals(); }

    /// "12.345" -> 12.345e18
    function parse(string memory text) public pure returns (uint256 x) {
        bytes memory b = bytes(text);
        uint256 places;
        bool point;
        for (uint256 i; i < b.length; i++) {
            if (b[i] == "." && !point) { point = true; continue; }
            require(b[i] >= "0" && b[i] <= "9" && places < 18, "price: digits and one point only");
            x = x * 10 + uint8(b[i]) - 48;
            if (point) places++;
        }
        x *= 10 ** (18 - places);
        require(x > 0, "price: missing");
    }

    function routes() public pure returns (PactolusFeeRouterV3.RouteInit[] memory r) {
        // last number: the pace (stepBps). Chosen from two weeks of pool prices: tokens that move about 3% a day 50,
        // 10% a day 100, around 50% a day 200. At 50 the last ones would hardly ever have sold.
        // The number before it, maxFee, is the pool's fee and 1,000 more: Uniswap can add that much as a protocol fee at any time.
        // The two sqrt prices at the end stay 0 here, which the constructor refuses: bounded() fills them in.
        // maxSwap: under a tenth of the 1% depth at block 33,283,000, which was 15,604 KNTQ, 10,961 ICE, 165 MONTRA,
        // 489,551 HERMES, 537,275 EQTR, 0.68 EQTSLA and 2.93 WSPYX. The thin pools change by the hour (WSPYX had 0.72 that
        // day), so MONTRA, EQTSLA and WSPYX have a quarter or more to spare. checkDepth() measures it again and decides.
        r = new PactolusFeeRouterV3.RouteInit[](7);
        r[0] = PactolusFeeRouterV3.RouteInit(KNTQ, PoolKey(address(0), KNTQ, 3000, 60, address(0)), 1_200e18, 4000, 50, 0, 0);
        r[1] = PactolusFeeRouterV3.RouteInit(ICE, PoolKey(ICE, USDC, 10_000, 100, address(0)), 180e18, 11_000, 200, 0, 0);
        r[2] = PactolusFeeRouterV3.RouteInit(MONTRA, PoolKey(MONTRA, USDC, 20_000, 200, address(0)), 12e18, 21_000, 100, 0, 0);
        r[3] = PactolusFeeRouterV3.RouteInit(HERMES, PoolKey(HERMES, USDC, 40_000, 400, address(0)), 40_000e18, 41_000, 200, 0, 0);
        r[4] = PactolusFeeRouterV3.RouteInit(EQTR, PoolKey(address(0), EQTR, 0x800000, 200, MONTRA_HOOK), 40_000e18, 25_000, 200, 0, 0);
        r[5] = PactolusFeeRouterV3.RouteInit(EQTSLA, PoolKey(address(0), EQTSLA, 3000, 60, address(0)), 0.05e8, 4000, 50, 0, 0);
        r[6] = PactolusFeeRouterV3.RouteInit(WSPYX, PoolKey(address(0), WSPYX, 3000, 60, address(0)), 0.05e18, 4000, 50, 0, 0);
    }
}
