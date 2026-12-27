// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {FeeBox, SwapParams, PoolKey} from "../src/FeeBox.sol";
import {FeeRoad} from "../src/FeeRoad.sol";
import {Token} from "./FeeRoad.t.sol";

address constant EL = 0x7D29d8047B905000459c0E80c34a26CeedcB47b2;
address constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

/// A MOCK of a V9 vault that can cheat. The real vault is in FeeBoxFork.t.sol. 1 HYPE = 100 USDC here, a share is worth $1.
contract MockVault {
    address public currency0;
    address public currency1 = EL;
    uint24 public fee = 3000;
    int24 public tickSpacing = 60;
    address public hooks;
    address public poolManager;
    address public oracle;
    uint160 public refSqrtPriceX96;
    uint64 public refUpdatedAt;
    uint160 public spot;
    uint256 public totalSupply;
    uint256 public accFee0;
    uint256 public accFee1;
    mapping(address => uint256) public balanceOf;
    mapping(address => uint256) public income0;
    mapping(address => uint256) public income1;
    mapping(address => uint256) public incomeSnap0;
    mapping(address => uint256) public incomeSnap1;
    mapping(address => bool) public incomeMode;
    uint256 public greed; // shares burned beyond the fees
    bool public shut;
    uint256 public hype;

    constructor(address pm) payable {
        (poolManager, oracle) = (pm, address(new MockCheck()));
        refSqrtPriceX96 = spot = root(100);
        refUpdatedAt = uint64(block.timestamp);
    }

    receive() external payable {}

    function root(uint256 dollars) public pure returns (uint160) {
        uint256 y = dollars * 1e6 * 1e18; // price = USDC units per wei
        uint256 z = y;
        uint256 x = y / 2 + 1;
        while (x < z) (z, x) = (x, (y / x + x) / 2);
        return uint160(z * 2 ** 96 / 1e18);
    }

    function set(uint160 ref, uint160 spot_, uint64 at) external {
        (refSqrtPriceX96, spot, refUpdatedAt) = (ref, spot_, at);
    }

    function setPool(address c0, address c1, uint24 f, address h) external {
        (currency0, currency1, fee, hooks) = (c0, c1, f, h);
    }

    function setGreed(uint256 g) external {
        greed = g;
    }

    function setShut(bool s) external {
        shut = s;
    }

    function sqrtPrice() external view returns (uint160, int24) {
        return (spot, 0);
    }

    function mint(address to, uint256 n) external {
        balanceOf[to] += n;
        totalSupply += n;
    }

    function getTotalAmounts() external view returns (uint256, uint256) {
        return (0, totalSupply / 1e12);
    }

    function earn(uint256 perShare0, uint256 perShare1) external {
        accFee0 += perShare0;
        accFee1 += perShare1;
    }

    uint256 public pending; // fees in the pool that nobody has counted yet

    function hold(uint256 perShare1) external {
        pending = perShare1;
    }

    function compound() public {
        require(!shut, "shut");
        accFee1 += pending;
        pending = 0;
    }

    function setIncomeMode(bool on) external {
        incomeMode[msg.sender] = on;
    }

    function transfer(address to, uint256 n) external returns (bool) {
        balanceOf[msg.sender] -= n;
        balanceOf[to] += n;
        return true;
    }

    function transferFrom(address f, address to, uint256 n) external returns (bool) {
        (incomeSnap0[to], incomeSnap1[to]) = (accFee0, accFee1);
        balanceOf[f] -= n;
        balanceOf[to] += n;
        return true;
    }

    function claimIncome(address to, uint256, uint256) external returns (uint256 a0, uint256 a1) {
        compound();
        uint256 b = balanceOf[msg.sender];
        a0 = income0[msg.sender] + b * (accFee0 - incomeSnap0[msg.sender]) / 1e36;
        a1 = income1[msg.sender] + b * (accFee1 - incomeSnap1[msg.sender]) / 1e36;
        (income0[msg.sender], income1[msg.sender]) = (0, 0);
        (incomeSnap0[msg.sender], incomeSnap1[msg.sender]) = (accFee0, accFee1);
        uint256 shares = (a0 * 100 / 1e12 + a1) * 1e12 + greed;
        require(shares > 0, "ZeroShares");
        balanceOf[msg.sender] -= shares;
        totalSupply -= shares;
        Token(EL).mint(to, a1 + greed / 1e12);
        (bool ok,) = to.call{value: a0}("");
        require(ok);
    }
}

contract MockCheck {
    bool public no;

    function set(bool x) external {
        no = x;
    }

    function checkFor(address, uint160) external view returns (uint160) {
        require(!no, "CheckDisagrees");
        return 0;
    }
}

/// A MOCK pool manager: pays `bps` of the fair price and takes `part` percent of what is offered.
contract MockPool {
    uint256 public bps = 9970;
    uint256 public part = 100;
    uint160 public limit;
    uint256 owed;

    receive() external payable {}

    function set(uint256 b, uint256 p) external {
        (bps, part) = (b, p);
    }

    function unlock(bytes calldata d) external returns (bytes memory) {
        return FeeBox(payable(msg.sender)).unlockCallback(d);
    }

    function swap(PoolKey memory, SwapParams memory p, bytes calldata) external returns (int256) {
        limit = p.sqrtPriceLimitX96;
        owed = uint256(-p.amountSpecified) * part / 100;
        uint256 out = owed * 100 * bps / 10_000 / 1e12;
        Token(EL).mint(address(this), out);
        return (-int256(owed) << 128) | int256(out);
    }

    function settle() external payable returns (uint256) {
        require(msg.value == owed);
        return owed;
    }

    function take(address t, address to, uint256 n) external {
        Token(t).transfer(to, n);
    }

    /// not during a sale
    function poke(FeeBox b) external {
        b.unlockCallback(abi.encode(uint256(1), uint160(1)));
    }
}

contract FeeBoxTest is Test {
    MockPool pm;
    MockVault v;
    FeeBox box;
    address user = makeAddr("user");
    address other = makeAddr("other");
    address bot = makeAddr("bot");
    address stranger = makeAddr("stranger");

    function setUp() public {
        vm.chainId(99801);
        vm.warp(1_800_000_000);
        vm.etch(EL, type(Token).runtimeCode);
        pm = new MockPool();
        v = new MockVault(address(pm));
        vm.deal(address(v), 1e24);
        box = _box(user);
        v.mint(user, 1000e18);
        vm.startPrank(user);
        box.park(1000e18);
        vm.stopPrank();
    }

    function _box(address who) internal returns (FeeBox b) {
        b = new FeeBox(who, address(v), bot, who);
        FeeRoad r = new FeeRoad(who, who);
        vm.etch(b.road(), address(r).code);
    }

    function _collect(uint256 least) internal returns (uint256) {
        vm.prank(bot);
        return box.collect(least);
    }

    /// 0.01 HYPE and 2 USDC of fees for 1000 shares
    function _earn() internal {
        v.earn(1e16 * 1e36 / 1000e18, 2e6 * 1e36 / uint256(1000e18));
    }

    function test_the_road_is_the_owners_and_the_one_the_program_knows() public view {
        bytes32 h = keccak256(abi.encodePacked(type(FeeRoad).creationCode, abi.encode(user, user)));
        assertEq(box.road(), vm.computeCreate2Address(0, h, DEPLOYER));
        assertEq(FeeRoad(box.road()).account(), user);
    }

    function test_fees_go_to_the_road_and_only_shares_worth_them_are_gone() public {
        _earn();
        uint256 sent = _collect(0);
        assertApproxEqAbs(sent, 2e6 + 1e6 * 9970 / 10_000, 2);
        assertEq(Token(EL).balanceOf(box.road()), sent);
        assertEq(box.sent(), sent);
        assertApproxEqAbs(v.balanceOf(address(box)), 1000e18 - 3e18, 1e13);
        vm.prank(bot);
        vm.expectRevert(FeeBox.NothingYet.selector); // a repeat takes nothing
        box.collect(0);
    }

    function test_fees_from_before_parking_do_not_count() public {
        FeeBox late = _box(other);
        v.mint(other, 1000e18);
        v.hold(5e6 * 1e36 / uint256(1000e18));
        vm.prank(other);
        late.park(1000e18);
        vm.prank(bot);
        vm.expectRevert(FeeBox.NothingYet.selector);
        late.collect(0);
        assertEq(v.balanceOf(address(late)), 1000e18);
    }

    function test_no_fees_no_money_whatever_the_price_does() public {
        v.set(v.root(50), v.root(50), uint64(block.timestamp));
        vm.prank(bot);
        vm.expectRevert(FeeBox.NothingYet.selector);
        box.collect(0);
        assertEq(v.balanceOf(address(box)), 1000e18);
    }

    /// A vault that burns more than the fees are worth, by more than a tenth of a percent, is refused as a whole.
    function testFuzz_the_deposit_is_never_spent(uint96 greed) public {
        _earn();
        v.setGreed(greed);
        uint256 before = v.balanceOf(address(box));
        vm.prank(bot);
        try box.collect(0) {
            assertLe(before - v.balanceOf(address(box)), 3e18 * 1002 / 1000 + 1e13);
        } catch {
            assertEq(v.balanceOf(address(box)), before);
        }
        v.setGreed(1e18);
        vm.prank(bot);
        vm.expectRevert();
        box.collect(0);
    }

    /// found by the random test above: with one wei of a share left, the vault's value rounds to nothing
    function test_a_vault_that_burns_nearly_everything() public {
        uint96[4] memory greed = [uint96(996999999999999999999), 996999999999999999000, 996999999000000000000, 997000000000000000000];
        for (uint256 i; i < 4; i++) {
            uint256 snap = vm.snapshotState();
            testFuzz_the_deposit_is_never_spent(greed[i]);
            vm.revertToState(snap);
        }
    }

    function test_a_greedy_vault_by_name() public {
        _earn();
        v.setGreed(1e18);
        vm.prank(bot);
        vm.expectRevert(FeeBox.DepositTouched.selector);
        box.collect(0);
    }

    function test_price_guards() public {
        _earn();
        uint160 p = v.root(100);
        v.set(p, p, uint64(block.timestamp - 15 minutes - 1));
        _refused(FeeBox.OldPrice.selector);
        v.set(p, uint160(uint256(p) * 10_060 / 10_000), uint64(block.timestamp)); // the price is 1.2% up
        _refused(FeeBox.PriceMoved.selector);
        v.set(p, uint160(uint256(p) * 9_940 / 10_000), uint64(block.timestamp));
        _refused(FeeBox.PriceMoved.selector);
        v.set(p, p, uint64(block.timestamp));
        MockCheck(v.oracle()).set(true);
        vm.prank(bot);
        vm.expectRevert("CheckDisagrees");
        box.collect(0);
        MockCheck(v.oracle()).set(false);
        pm.set(9850, 100); // 1.5% less than fair: more than the limit and the pool's fee
        _refused(FeeBox.Slippage.selector);
        pm.set(9970, 100);
        _refused2(3e6); // more than there is
        assertGt(_collect(29e5), 0);
    }

    function _refused(bytes4 why) internal {
        vm.prank(bot);
        vm.expectRevert(why);
        box.collect(0);
    }

    function _refused2(uint256 least) internal {
        vm.prank(bot);
        vm.expectRevert(FeeBox.Slippage.selector);
        box.collect(least);
    }

    /// The limit is 1% under the higher one of pool and reference.
    function test_the_limit_of_the_sale() public {
        uint160 p = v.root(100);
        for (uint256 i; i < 2; i++) {
            _earn();
            v.set(p, uint160(uint256(p) * (i == 0 ? 10_040 : 9_960) / 10_000), uint64(block.timestamp));
            _collect(0);
            uint256 top = i == 0 ? uint256(p) * 10_040 / 10_000 : p;
            assertApproxEqRel(uint256(pm.limit()) * pm.limit(), top * top * 99 / 100, 1e12);
        }
    }

    function test_what_the_pool_does_not_take_waits_here() public {
        _earn();
        pm.set(9970, 40);
        _collect(0);
        assertApproxEqAbs(address(box).balance, 6e15, 10);
        v.setShut(true); // the vault pays nothing now, the rest is sold all the same
        pm.set(9970, 100);
        assertGt(_collect(0), 59e4);
        assertEq(address(box).balance, 0);
    }

    /// Nobody but the owner gets anything out, and nobody but bot and owner can start a sale.
    function testFuzz_strangers_can_do_nothing(address who, address to) public {
        vm.assume(who != user && who != bot);
        _earn();
        vm.startPrank(who);
        vm.expectRevert(FeeBox.NotBot.selector);
        box.collect(0);
        vm.stopPrank();
        address[2] memory both = [who, bot];
        for (uint256 i; i < 2; i++) {
            vm.startPrank(both[i]);
            vm.expectRevert(FeeBox.NotOwner.selector);
            box.leave(to);
            vm.expectRevert(FeeBox.NotOwner.selector);
            box.take(address(v), to);
            vm.expectRevert(FeeBox.NotOwner.selector);
            box.setBot(to);
            vm.expectRevert(FeeBox.NotOwner.selector);
            box.park(1);
            vm.expectRevert(FeeBox.BadCallback.selector);
            box.unlockCallback(abi.encode(uint256(1), uint160(1)));
            vm.stopPrank();
        }
        vm.expectRevert(FeeBox.BadCallback.selector); // the pool itself, but no sale of ours is running
        pm.poke(box);
    }

    function test_the_owner_leaves_with_everything_while_all_else_is_broken() public {
        _earn();
        pm.set(9970, 40);
        _collect(0);
        uint256 rest = address(box).balance;
        Token(EL).mint(address(box), 5);
        v.set(0, 0, 0);
        v.setShut(true);
        uint256 shares = v.balanceOf(address(box));
        vm.prank(user);
        box.leave(other);
        assertEq(v.balanceOf(other), shares);
        assertEq(other.balance, rest);
        assertEq(Token(EL).balanceOf(other), 5);
    }

    function test_leave_is_not_held_up_by_usdc_or_hype_that_cannot_go() public {
        vm.deal(address(box), 1 ether);
        Token(EL).mint(address(box), 5e6);
        Token(EL).block_(other, true);
        vm.etch(other, hex"fd"); // refuses HYPE
        vm.prank(user);
        box.leave(other);
        assertEq(v.balanceOf(other), 1000e18);
        vm.startPrank(user);
        box.take(address(0), user);
        box.take(EL, user);
        vm.expectRevert(FeeBox.NothingYet.selector);
        box.take(EL, user);
        vm.expectRevert(FeeBox.BadReceiver.selector);
        box.leave(address(box));
        vm.stopPrank();
        assertEq(user.balance, 1 ether);
        assertEq(Token(EL).balanceOf(user), 5e6);
    }

    function test_nothing_is_sent_before_the_road_with_its_exit_is_there() public {
        _earn();
        vm.etch(box.road(), "");
        _refused(FeeBox.NoRoad.selector);
    }

    function test_the_bot_can_be_switched_off() public {
        _earn();
        vm.prank(user);
        box.setBot(address(0));
        _refused(FeeBox.NotBot.selector);
        vm.prank(address(0));
        vm.expectRevert(FeeBox.NotBot.selector);
        box.collect(0);
        vm.prank(user);
        box.collect(0); // the owner may
    }

    function test_two_users_stay_apart() public {
        FeeBox b2 = _box(other);
        v.mint(other, 500e18);
        vm.prank(other);
        b2.park(500e18);
        assertTrue(b2.road() != box.road());
        v.earn(0, 2e6 * 1e36 / uint256(1000e18));
        vm.prank(bot);
        b2.collect(0);
        assertEq(Token(EL).balanceOf(b2.road()), 1e6);
        assertEq(Token(EL).balanceOf(box.road()), 0);
        assertEq(v.balanceOf(address(box)), 1000e18);
        _collect(0);
        assertEq(Token(EL).balanceOf(box.road()), 2e6);
        vm.prank(other);
        vm.expectRevert(FeeBox.NotOwner.selector);
        box.leave(other);
    }

    function test_what_it_is_not_made_for() public {
        vm.expectRevert(FeeBox.BadOwner.selector);
        new FeeBox(address(0), address(v), bot, address(0));
        vm.expectRevert(FeeBox.BadOwner.selector);
        new FeeBox(bot, address(v), bot, bot);
        vm.expectRevert(FeeBox.BadOwner.selector);
        new FeeBox(address(v), address(v), bot, address(v));
        address[4] memory c0 = [address(1), address(0), address(0), address(0)];
        address[4] memory c1 = [EL, address(2), EL, EL];
        uint24[4] memory fee = [uint24(3000), 3000, 10_001, 3000];
        address[4] memory hook = [address(0), address(0), address(0), address(3)];
        for (uint256 i; i < 4; i++) {
            v.setPool(c0[i], c1[i], fee[i], hook[i]);
            vm.expectRevert(FeeBox.BadVault.selector);
            new FeeBox(user, address(v), bot, user);
        }
        v.setPool(address(0), EL, 3000, address(0));
        uint24[3] memory ids = [99901, 998, 999];
        for (uint256 i; i < 3; i++) {
            vm.chainId(ids[i]);
            vm.expectRevert(FeeBox.WrongChain.selector);
            new FeeBox(user, address(v), bot, user);
        }
    }
}
