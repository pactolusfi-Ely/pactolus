// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test, console2} from "forge-std/Test.sol";
import {PactolusVault} from "../reference/PactolusVault.sol";
import {PactolusFactory} from "../reference/PactolusFactory.sol";
import {TickMath} from "../src/lib/TickMath.sol";
import {
    PoolKey, ModifyLiquidityParams, SwapParams, IPoolManager, IUnlockCallback, IStateView
} from "../src/interfaces/IUniswapV4.sol";

interface IPoolManagerInit {
    function initialize(PoolKey memory key, uint160 sqrtPriceX96) external returns (int24);
}

contract MockToken {
    string public symbol = "GOLD";
    uint8 public decimals = 18;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 v) external { balanceOf[to] += v; }
    function approve(address s, uint256 v) external returns (bool) { allowance[msg.sender][s] = v; return true; }

    function transfer(address to, uint256 v) external returns (bool) {
        balanceOf[msg.sender] -= v;
        balanceOf[to] += v;
        return true;
    }

    function transferFrom(address f, address to, uint256 v) external returns (bool) {
        if (allowance[f][msg.sender] != type(uint256).max) allowance[f][msg.sender] -= v;
        balanceOf[f] -= v;
        balanceOf[to] += v;
        return true;
    }
}

/// @dev seeds background liquidity and swaps against the real PoolManager
contract Router is IUnlockCallback {
    IPoolManager immutable pm;
    PoolKey key;

    constructor(IPoolManager _pm, PoolKey memory _key) {
        pm = _pm;
        key = _key;
    }

    receive() external payable {}

    function addLiquidity(int24 l, int24 u, int256 liq) external payable {
        pm.unlock(abi.encode(uint8(0), abi.encode(l, u, liq)));
    }

    function swap(bool zeroForOne, uint256 amountIn) external payable {
        pm.unlock(abi.encode(uint8(1), abi.encode(zeroForOne, amountIn)));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(pm));
        (uint8 a, bytes memory args) = abi.decode(data, (uint8, bytes));
        int256 delta;
        if (a == 0) {
            (int24 l, int24 u, int256 liq) = abi.decode(args, (int24, int24, int256));
            (delta,) = pm.modifyLiquidity(key, ModifyLiquidityParams(l, u, liq, bytes32(0)), "");
        } else {
            (bool z, uint256 amt) = abi.decode(args, (bool, uint256));
            delta = pm.swap(
                key,
                SwapParams(z, -int256(amt), z ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1),
                ""
            );
        }
        _settle(key.currency0, int128(delta >> 128));
        _settle(key.currency1, int128(delta));
        return "";
    }

    function _settle(address c, int128 amt) internal {
        if (amt < 0) {
            uint256 owe = uint256(uint128(-amt));
            if (c == address(0)) {
                pm.settle{value: owe}();
            } else {
                pm.sync(c);
                MockToken(c).transfer(address(pm), owe);
                pm.settle();
            }
        } else if (amt > 0) {
            pm.take(c, address(this), uint256(uint128(amt)));
        }
    }
}

contract PactolusVaultForkTest is Test {
    IPoolManager constant PM = IPoolManager(0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1);
    IStateView constant SV = IStateView(0x27eD73aE0652fdCf71d6793412A7525f32bE9dfE);

    MockToken gold;
    PoolKey key;
    Router router;
    PactolusFactory factory;
    PactolusVault vault;

    address keeper = makeAddr("keeper");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        vm.createSelectFork(vm.rpcUrl("elysium"));
        gold = new MockToken();
        key = PoolKey(address(0), address(gold), 3000, 60, address(0));
        IPoolManagerInit(address(PM)).initialize(key, uint160(2 ** 96)); // 1 GOLD = 1 HYPE

        router = new Router(PM, key);
        vm.deal(address(router), 1_000_000 ether);
        gold.mint(address(router), 1_000_000 ether);
        router.addLiquidity(-60_000, 60_000, 100_000 ether); // background liquidity

        factory = new PactolusFactory(PM, SV, address(this), keeper, treasury);
        vault = PactolusVault(
            payable(factory.createVault(key, -600, 600, 1000, 1_000_000 ether, false, "Pactolus HYPE/GOLD", "pHYPE-GOLD"))
        );

        for (uint256 i; i < 2; i++) {
            address u = i == 0 ? alice : bob;
            vm.deal(u, 1_000 ether);
            gold.mint(u, 1_000 ether);
            vm.prank(u);
            gold.approve(address(vault), type(uint256).max);
        }
        _postRef();
    }

    function _postRef() internal {
        (uint160 sp,) = vault.sqrtPrice();
        vm.prank(keeper);
        vault.postReferencePrice(sp);
    }

    function _value(uint256 a0, uint256 a1) internal view returns (uint256) {
        (uint160 sp,) = vault.sqrtPrice();
        uint256 px = uint256(sp) * uint256(sp) / 2 ** 96 * 1e18 / 2 ** 96; // GOLD per HYPE, 1e18
        return a0 + a1 * 1e18 / px;
    }

    function test_fullLifecycle() public {
        // deposits
        vm.prank(alice);
        (uint256 sa, uint256 a0, uint256 a1) = vault.deposit{value: 100 ether}(100 ether, 100 ether, 0, alice);
        console2.log("alice shares/HYPE/GOLD", sa, a0, a1);
        assertGt(vault.positionLiquidity(), 0, "position minted");

        vm.prank(bob);
        (uint256 sb, uint256 b0,) = vault.deposit{value: 50 ether}(50 ether, 50 ether, 0, bob);
        assertApproxEqRel(sb * 2, sa, 0.001e18, "bob gets half of alice's shares");
        assertEq(bob.balance, 1_000 ether - b0, "unused HYPE refunded");

        // traders churn back and forth -> fees
        for (uint256 i; i < 20; i++) {
            router.swap(true, 20 ether);
            router.swap(false, 20 ether);
        }
        (uint256 f0, uint256 f1) = vault.pendingFees();
        assertGt(f0 + f1, 0, "fees accrued");
        _postRef();
        vault.compound();
        assertGt(gold.balanceOf(treasury) + treasury.balance, 0, "performance fee paid");

        // heavy HYPE selling pushes price below the range -> vault is all HYPE; keeper re-centres with a swap
        router.swap(true, 5_000 ether);
        (, int24 tick) = vault.sqrtPrice();
        assertLt(tick, vault.lower(), "out of range");
        _postRef();
        (uint256 t0, uint256 t1) = vault.getTotalAmounts();
        console2.log("after move: tick / HYPE / GOLD", uint256(int256(-tick)), t0, t1);
        int24 c = tick / 60 * 60;
        vm.prank(keeper);
        vault.rebalance(c - 600, c + 600, true, t0 / 2, 0); // sell half the HYPE for GOLD
        (, int24 tick2) = vault.sqrtPrice();
        assertTrue(tick2 >= vault.lower() && tick2 < vault.upper(), "back in range");
        (uint256 idle0, uint256 idle1) = (address(vault).balance, gold.balanceOf(address(vault)));
        (t0, t1) = vault.getTotalAmounts();
        console2.log("idle after rebalance HYPE/GOLD", idle0, idle1);
        assertLt(_value(idle0, idle1), _value(t0, t1) / 5, "most funds deployed");

        // withdrawals: pro-rata, everyone exits, vault is empty but dust
        uint256 aliceBefore = alice.balance;
        uint256 aliceGold = gold.balanceOf(alice);
        vm.prank(alice);
        (uint256 w0, uint256 w1) = vault.withdraw(sa, 0, 0, alice);
        assertEq(alice.balance - aliceBefore, w0);
        assertEq(gold.balanceOf(alice) - aliceGold, w1);
        vm.prank(bob);
        (uint256 x0, uint256 x1) = vault.withdraw(sb, 0, 0, bob);
        assertApproxEqRel(_value(w0, w1), 2 * _value(x0, x1), 0.002e18, "pro-rata exits");
        (t0, t1) = vault.getTotalAmounts();
        assertLt(t0 + t1, 1e9, "only dead-share dust left");
        console2.log("alice in value / out value", _value(a0, a1), _value(w0, w1));
    }

    function test_withdrawWorksWhilePausedAndStale() public {
        vm.prank(alice);
        (uint256 s,,) = vault.deposit{value: 10 ether}(10 ether, 10 ether, 0, alice);
        vault.setPaused(true);
        vm.warp(block.timestamp + 2 days);
        vm.prank(alice);
        (uint256 w0, uint256 w1) = vault.withdraw(s, 0, 0, alice);
        assertGt(w0 + w1, 19 ether);
    }

    function test_depositGuards() public {
        vm.warp(block.timestamp + 16 minutes);
        vm.prank(alice);
        vm.expectRevert(PactolusVault.StaleReference.selector);
        vault.deposit{value: 1 ether}(1 ether, 1 ether, 0, alice);

        _postRef();
        router.swap(true, 3_000 ether); // manipulate price beyond 1.5%
        vm.prank(alice);
        vm.expectRevert(PactolusVault.PriceDeviation.selector);
        vault.deposit{value: 1 ether}(1 ether, 1 ether, 0, alice);

        _postRef();
        vault.setCap(1 ether);
        vm.prank(alice);
        vm.expectRevert(PactolusVault.CapExceeded.selector);
        vault.deposit{value: 10 ether}(10 ether, 10 ether, 0, alice);
    }

    function test_onlyKeeperRebalances() public {
        vm.prank(alice);
        vm.expectRevert(PactolusVault.NotKeeper.selector);
        vault.rebalance(-1200, 1200, false, 0, 0);
        vm.prank(alice);
        vm.expectRevert(PactolusVault.NotKeeper.selector);
        vault.postReferencePrice(uint160(2 ** 96));
    }

    function test_hookedPoolsRejected() public {
        PoolKey memory k = PoolKey(address(0), address(gold), 3000, 60, address(0x1234));
        vm.expectRevert(PactolusFactory.HookedPool.selector);
        factory.createVault(k, -600, 600, 1000, 1 ether, false, "x", "x");
    }
}
