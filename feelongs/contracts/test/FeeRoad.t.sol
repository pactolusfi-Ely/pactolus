// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {FeeRoad, IERC20} from "../src/FeeRoad.sol";

contract Token {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    function mint(address to, uint256 n) external {
        balanceOf[to] += n;
    }

    function approve(address s, uint256 n) external returns (bool) {
        allowance[msg.sender][s] = n;
        return true;
    }

    function transferFrom(address f, address t, uint256 n) external returns (bool) {
        allowance[f][msg.sender] -= n;
        balanceOf[f] -= n;
        balanceOf[t] += n;
        return true;
    }

    /// a token's issuer can refuse somebody, as Circle can
    mapping(address => bool) public blocked;

    function block_(address who, bool yes) external {
        blocked[who] = yes;
    }

    function transfer(address t, uint256 n) external returns (bool) {
        require(!blocked[msg.sender] && !blocked[t], "blocked");
        balanceOf[msg.sender] -= n;
        balanceOf[t] += n;
        return true;
    }

    function burn(address f, uint256 n) external {
        balanceOf[f] -= n;
    }
}

contract Router {
    address public token;
    address public to;
    uint256 public amount;
    uint256 public lazy;

    function setLazy(uint256 n) external {
        lazy = n;
    }

    function outboundTransfer(address t, address to_, uint256 n, uint256 g, uint256 p, bytes calldata d)
        external
        payable
        returns (bytes memory)
    {
        require(g == 0 && p == 0 && d.length == 0 && msg.value == 0, "EXTRA_DATA_DISABLED");
        (token, to, amount) = (t, to_, n);
        Token(0x7D29d8047B905000459c0E80c34a26CeedcB47b2).burn(msg.sender, n - lazy);
        return abi.encode(uint256(77));
    }
}

contract Circle {
    mapping(address => uint256) public credited;
    uint32 public dex = 9;
    bool public paused;

    function pause(bool p) external {
        paused = p;
    }

    function depositFor(address who, uint256 n, uint32 d) external {
        require(!paused, "Pausable: paused");
        Token(0x2B3370eE501B4a559b57D449569354196457D8Ab).transferFrom(msg.sender, address(this), n);
        credited[who] += n;
        dex = d;
    }
}

contract Exists {
    mapping(address => bool) public known;

    fallback(bytes calldata d) external returns (bytes memory) {
        return abi.encode(known[abi.decode(d, (address))]);
    }
}

contract Pusher {
    FeeRoad immutable road;

    constructor(FeeRoad r) {
        road = r;
    }

    receive() external payable {
        road.push();
    }
}

contract FeeRoadTest is Test {
    address constant EL = 0x7D29d8047B905000459c0E80c34a26CeedcB47b2;
    address constant HY = 0x2B3370eE501B4a559b57D449569354196457D8Ab;
    address constant ROUTER = 0x89659883a9d980925733B0A698F117AAb65ac718;
    address constant CIRCLE = 0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206;
    address constant EXISTS = 0x0000000000000000000000000000000000000810;
    address user = makeAddr("user");
    address stranger = makeAddr("stranger");
    FeeRoad road;

    function setUp() public {
        vm.etch(EL, type(Token).runtimeCode);
        vm.etch(HY, type(Token).runtimeCode);
        vm.etch(ROUTER, type(Router).runtimeCode);
        vm.etch(CIRCLE, type(Circle).runtimeCode);
        vm.etch(EXISTS, type(Exists).runtimeCode);
        vm.chainId(99801);
        road = new FeeRoad(user, user);
    }

    function _known(bool yes) internal {
        vm.store(EXISTS, keccak256(abi.encode(user, uint256(0))), bytes32(uint256(yes ? 1 : 0)));
    }

    function test_elysium_sends_all_to_itself() public {
        Token(EL).mint(address(road), 7e6);
        vm.expectEmit(address(road));
        emit FeeRoad.Moved(7e6, 77);
        vm.prank(stranger);
        assertEq(road.push(), 7e6);
        assertEq(Router(ROUTER).token(), HY);
        assertEq(Router(ROUTER).to(), address(road));
        assertEq(Router(ROUTER).amount(), 7e6);
        assertEq(road.moved(), 7e6);
        vm.expectRevert(FeeRoad.TooLittle.selector);
        road.push(); // a repeat sends nothing
    }

    function test_no_crumbs() public {
        Token(EL).mint(address(road), 5e6 - 1);
        vm.expectRevert(FeeRoad.TooLittle.selector);
        road.push();
        Token(EL).mint(address(road), 1);
        road.push();
    }

    function test_a_bridge_that_leaves_something_behind_is_refused() public {
        Router(ROUTER).setLazy(1);
        Token(EL).mint(address(road), 7e6);
        vm.expectRevert(FeeRoad.NotMoved.selector);
        road.push();
        assertEq(road.moved(), 0);
    }

    function testFuzz_hyperevm_credits_only_the_account(uint64 n, address who) public {
        vm.assume(n > 0);
        vm.chainId(998);
        _known(true);
        Token(HY).mint(address(road), n);
        vm.prank(who);
        assertEq(road.push(), n);
        assertEq(Circle(CIRCLE).credited(user), n);
        assertEq(Circle(CIRCLE).dex(), 0);
        assertEq(Token(HY).balanceOf(address(road)), 0);
        assertEq(Token(HY).allowance(address(road), CIRCLE), 0);
        vm.expectRevert(FeeRoad.TooLittle.selector);
        road.push();
    }

    function test_waits_until_the_account_exists() public {
        vm.chainId(998);
        Token(HY).mint(address(road), 7e6);
        vm.expectRevert(FeeRoad.NoAccountYet.selector);
        road.push();
        assertEq(Token(HY).balanceOf(address(road)), 7e6);
        _known(true);
        road.push();
        assertEq(Circle(CIRCLE).credited(user), 7e6);
    }

    function test_a_missing_account_lookup_counts_as_no() public {
        vm.chainId(998);
        vm.etch(EXISTS, "");
        Token(HY).mint(address(road), 7e6);
        vm.expectRevert(FeeRoad.NoAccountYet.selector);
        road.push();
    }

    function test_circle_paused_keeps_the_money_for_later() public {
        vm.chainId(998);
        _known(true);
        Token(HY).mint(address(road), 7e6);
        Circle(CIRCLE).pause(true);
        vm.expectRevert("Pausable: paused");
        road.push();
        Circle(CIRCLE).pause(false);
        road.push();
        assertEq(Circle(CIRCLE).credited(user), 7e6);
    }

    function test_other_chains_and_bad_accounts() public {
        vm.chainId(999);
        vm.expectRevert(FeeRoad.WrongChain.selector);
        new FeeRoad(user, user);
        vm.expectRevert(FeeRoad.WrongChain.selector);
        road.push();
        vm.chainId(99901);
        vm.expectRevert(FeeRoad.WrongChain.selector);
        new FeeRoad(user, user);
        vm.chainId(998);
        address[3] memory bad = [address(0), CIRCLE, 0x2000000000000000000000000000000000000000];
        for (uint256 i; i < 3; i++) {
            vm.expectRevert(FeeRoad.BadAccount.selector);
            new FeeRoad(user, bad[i]);
        }
    }

    // ---- the safety exit ----

    function _exit(address token, address to) internal returns (uint256) {
        vm.prank(user);
        return road.exit(token, to);
    }

    function test_exit_when_the_bridge_refuses() public {
        Token(EL).mint(address(road), 7e6);
        vm.etch(ROUTER, hex"fd"); // every call fails
        vm.expectRevert();
        road.push();
        assertEq(_exit(EL, user), 7e6);
        assertEq(Token(EL).balanceOf(user), 7e6);
        assertEq(road.moved(), 0);
        assertEq(road.tripCount(), 0); // what left by the exit is no trip
    }

    function test_exit_with_less_than_a_trip() public {
        Token(EL).mint(address(road), 1);
        assertEq(_exit(EL, user), 1);
    }

    function test_exit_on_hyperevm_when_circle_is_gone_or_the_account_never_comes() public {
        vm.chainId(998);
        Token(HY).mint(address(road), 7e6);
        vm.expectRevert(FeeRoad.NoAccountYet.selector);
        road.push();
        _known(true);
        Circle(CIRCLE).pause(true);
        vm.expectRevert("Pausable: paused");
        road.push();
        vm.etch(CIRCLE, "");
        vm.expectRevert();
        road.push();
        assertEq(_exit(HY, user), 7e6);
        assertEq(road.tripCount(), 0);
    }

    function test_a_blocked_account_names_somebody_else() public {
        vm.chainId(998);
        Token(HY).mint(address(road), 7e6);
        Token(HY).block_(user, true);
        vm.prank(user);
        vm.expectRevert(FeeRoad.NotPaid.selector);
        road.exit(HY, user);
        address other = makeAddr("another wallet");
        _exit(HY, other);
        assertEq(Token(HY).balanceOf(other), 7e6);
    }

    /// Whoever calls and wherever it is: only the account gets out, and for everybody else nothing moves.
    function testFuzz_only_the_account_exits(address who, address to, uint64 n, bool there) public {
        vm.assume(who != user && n > 0);
        address usdc = there ? HY : EL;
        vm.chainId(there ? 998 : 99801);
        Token(usdc).mint(address(road), n);
        vm.deal(address(road), 1 ether);
        vm.startPrank(who);
        vm.expectRevert(FeeRoad.NotOwner.selector);
        road.exit(usdc, to);
        vm.expectRevert(FeeRoad.NotOwner.selector);
        road.exit(address(0), to);
        vm.expectRevert(FeeRoad.NotOwner.selector);
        road.stop(true);
        vm.stopPrank();
        assertEq(Token(usdc).balanceOf(address(road)), n);
        assertEq(address(road).balance, 1 ether);
    }

    function test_exit_takes_stray_hype_and_other_tokens() public {
        vm.deal(address(road), 1 ether); // a bridge refund arrives without a call
        assertEq(_exit(address(0), stranger), 1 ether);
        assertEq(stranger.balance, 1 ether);
        Token stray = new Token();
        stray.mint(address(road), 5);
        assertEq(_exit(address(stray), user), 5);
        vm.startPrank(user);
        vm.expectRevert(FeeRoad.TooLittle.selector);
        road.exit(address(0), user);
        stray.mint(address(road), 5);
        vm.expectRevert(FeeRoad.BadReceiver.selector);
        road.exit(address(stray), address(0));
        vm.expectRevert(FeeRoad.BadReceiver.selector);
        road.exit(address(stray), address(road));
        vm.stopPrank();
    }

    function test_exit_does_not_believe_a_token_that_says_no() public {
        Token(EL).mint(address(road), 7e6);
        vm.mockCall(EL, abi.encodeWithSignature("transfer(address,uint256)"), abi.encode(false));
        vm.prank(user);
        vm.expectRevert(FeeRoad.NotPaid.selector);
        road.exit(EL, user);
        vm.mockCall(EL, abi.encodeWithSignature("transfer(address,uint256)"), hex"01"); // garbage
        vm.prank(user);
        vm.expectRevert(FeeRoad.NotPaid.selector);
        road.exit(EL, user);
    }

    /// A stranger's push gets in first: the money is a step further and can still get out there, or it is on the account.
    function test_a_push_before_the_exit_loses_nothing_and_stop_ends_the_race() public {
        Token(EL).mint(address(road), 7e6);
        vm.prank(stranger);
        road.push();
        vm.prank(user);
        vm.expectRevert(FeeRoad.TooLittle.selector);
        road.exit(EL, user);
        vm.chainId(998);
        Token(HY).mint(address(road), 7e6); // it lands here
        _known(true);
        vm.prank(user);
        road.stop(true);
        vm.prank(stranger);
        vm.expectRevert(FeeRoad.IsStopped.selector);
        road.push();
        assertEq(_exit(HY, user), 7e6); // works while stopped
        vm.prank(user);
        road.stop(false);
        Token(HY).mint(address(road), 6e6);
        vm.prank(stranger);
        road.push();
        assertEq(Circle(CIRCLE).credited(user), 6e6);
    }

    /// The receiver of the exit pushes in between: every cent is still in one place.
    function test_a_receiver_that_calls_back() public {
        Token(EL).mint(address(road), 7e6);
        vm.deal(address(road), 1 ether);
        Pusher p = new Pusher(road);
        _exit(address(0), address(p));
        assertEq(address(p).balance, 1 ether);
        assertEq(road.moved(), 7e6);
        assertEq(Token(EL).balanceOf(address(road)), 0);
    }

    function test_every_push_is_written_down() public {
        vm.chainId(998);
        _known(true);
        for (uint256 i = 1; i < 4; i++) {
            vm.warp(1000 * i);
            Token(HY).mint(address(road), i * 1e6);
            road.push();
            (uint128 amount, uint64 time) = road.trips(i - 1);
            assertEq(amount, i * 1e6);
            assertEq(time, 1000 * i);
        }
        assertEq(road.tripCount(), 3);
        assertEq(road.moved(), 6e6);
    }

    /// The owner has to be able to call `exit` on both chains. The account may be a contract: money can only be pushed to it.
    function test_a_contract_cannot_own_a_road_but_be_its_account() public {
        address safe = address(new Token());
        for (uint256 i; i < 2; i++) {
            vm.chainId(i == 0 ? 99801 : 998);
            vm.expectRevert(FeeRoad.BadOwner.selector);
            new FeeRoad(safe, user);
            vm.expectRevert(FeeRoad.BadOwner.selector);
            new FeeRoad(address(0), user);
            FeeRoad r = new FeeRoad(user, safe);
            assertEq(r.account(), safe);
            vm.prank(safe);
            vm.expectRevert(FeeRoad.NotOwner.selector);
            r.stop(true);
            vm.prank(user);
            r.stop(true);
        }
        vm.etch(user, abi.encodePacked(hex"ef0100", address(safe)));
        new FeeRoad(user, safe);
        vm.etch(user, abi.encodePacked(hex"ef0200", address(safe)));
        vm.expectRevert(FeeRoad.BadOwner.selector);
        new FeeRoad(user, safe);
    }

    function test_no_native_coin_and_nothing_else() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(road).call{value: 1}("");
        assertFalse(ok);
        (ok,) = address(road).call(abi.encodeWithSignature("transfer(address,uint256)", stranger, 1));
        assertFalse(ok);
    }

    function test_a_contract_account_gets_nothing_before_the_owner_has_seen_it_work() public {
        address home = address(new Token());
        FeeRoad r = new FeeRoad(user, home);
        vm.chainId(998);
        vm.store(EXISTS, keccak256(abi.encode(home, uint256(0))), bytes32(uint256(1)));
        Token(HY).mint(address(r), 7e6);
        vm.expectRevert(FeeRoad.NotProven.selector);
        r.push();
        vm.expectRevert(FeeRoad.NotOwner.selector);
        r.setProven(true);
        vm.startPrank(user);
        r.setProven(true);
        vm.stopPrank();
        assertEq(r.push(), 7e6);
        assertTrue(new FeeRoad(user, user).proven());
    }
}

/// Against the real testnet contracts. Run with: FORK=1 forge test --match-contract FeeRoadFork
contract FeeRoadForkTest is Test {
    IERC20 constant USDC = IERC20(0x2B3370eE501B4a559b57D449569354196457D8Ab);
    address constant CIRCLE = 0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206;
    address constant GATEWAY = 0x792487eF5E423104bec94e8c58E814e5E0450cEA;
    address constant ELYSIUM_GATEWAY = 0x30545d8b24185DdFe83E75aB6939f867b664e2E1;
    address constant EL = 0x7D29d8047B905000459c0E80c34a26CeedcB47b2;
    address constant ACCOUNT = 0x22310fA58B512Acaa8Bf18caF4ca84F57aFaD77f;

    modifier fork(string memory rpc) {
        if (!vm.envOr("FORK", false)) vm.skip(true);
        vm.createSelectFork(rpc);
        _;
    }

    /// The real bridge gateway pays the road, the real deposit contract of Circle takes it for the account's perps.
    /// Only the account lookup is answered here: a fork has no HyperCore.
    function test_fork_hyperevm() public fork("https://rpc.hyperliquid-testnet.xyz/evm") {
        FeeRoad road = new FeeRoad(ACCOUNT, ACCOUNT);
        vm.mockCall(address(0x810), abi.encode(ACCOUNT), abi.encode(true));
        vm.prank(GATEWAY);
        (bool ok,) = address(USDC).call(abi.encodeWithSignature("transfer(address,uint256)", address(road), 7e6));
        assertTrue(ok);
        uint256 before = USDC.balanceOf(CIRCLE);
        vm.expectEmit(CIRCLE);
        emit SendAsset(ACCOUNT, 7e8, 0);
        road.push();
        assertEq(USDC.balanceOf(CIRCLE) - before, 7e6);
        assertEq(USDC.balanceOf(address(road)), 0);

        // and the exit, with the real USDC, also to somebody else
        vm.prank(GATEWAY);
        (ok,) = address(USDC).call(abi.encodeWithSignature("transfer(address,uint256)", address(road), 6e6));
        assertTrue(ok);
        vm.prank(ACCOUNT);
        road.exit(address(USDC), address(0xBEEF00000000000000001234567));
        assertEq(USDC.balanceOf(address(0xBEEF00000000000000001234567)), 6e6);
    }

    event SendAsset(address indexed coreRecipient, uint64 coreAmount, uint32 destinationDex);

    /// The real router and gateway of Elysium burn the USDC and name the road as the receiver. ArbSys is not there on a fork.
    function test_fork_elysium() public fork("https://testnet-rpc.elysium.kinetiq.xyz") {
        FeeRoad road = new FeeRoad(ACCOUNT, ACCOUNT);
        vm.prank(ELYSIUM_GATEWAY);
        (bool ok,) = EL.call(abi.encodeWithSignature("bridgeMint(address,uint256)", address(road), 7e6));
        assertTrue(ok);
        vm.mockCall(address(100), abi.encodeWithSignature("sendTxToL1(address,bytes)"), abi.encode(uint256(77)));
        vm.expectCall(address(100), abi.encodePacked(bytes4(keccak256("sendTxToL1(address,bytes)")), abi.encode(GATEWAY)));
        assertEq(road.push(), 7e6);
        assertEq(IERC20(EL).balanceOf(address(road)), 0);
        assertEq(road.moved(), 7e6);

        vm.prank(ELYSIUM_GATEWAY);
        (ok,) = EL.call(abi.encodeWithSignature("bridgeMint(address,uint256)", address(road), 3e6));
        assertTrue(ok);
        vm.prank(ACCOUNT);
        road.exit(EL, address(0xBEEF00000000000000001234567));
        assertEq(IERC20(EL).balanceOf(address(0xBEEF00000000000000001234567)), 3e6);
    }
}

/// Random sequences by everybody on both chains. HyperEVM and Elysium are one road here, switched by the chain id.
contract RoadHandler is Test {
    address constant EL = 0x7D29d8047B905000459c0E80c34a26CeedcB47b2;
    address constant HY = 0x2B3370eE501B4a559b57D449569354196457D8Ab;
    FeeRoad public road;
    address public user;
    address public out = makeAddr("out");
    uint256 public put;
    uint256 public stolen;

    constructor(FeeRoad r, address u) {
        (road, user) = (r, u);
    }

    function _side(bool there) internal returns (address) {
        vm.chainId(there ? 998 : 99801);
        return there ? HY : EL;
    }

    function give(uint64 n, bool there) external {
        Token(_side(there)).mint(address(road), n);
        put += n;
    }

    function push(address who, bool there) external {
        _side(there);
        vm.prank(who);
        try road.push() {} catch {}
    }

    function exit(address who, address to, bool there, bool asUser) external {
        address t = _side(there);
        if (asUser) (who, to) = (user, out);
        vm.prank(who);
        try road.exit(t, to) {
            if (who != user) stolen++;
        } catch {}
    }

    function stop(address who, bool yes, bool asUser) external {
        vm.prank(asUser ? user : who);
        try road.stop(yes) {
            if (!asUser && who != user) stolen++;
        } catch {}
    }
}

contract FeeRoadInvariantTest is Test {
    RoadHandler h;
    address constant EL = 0x7D29d8047B905000459c0E80c34a26CeedcB47b2;
    address constant HY = 0x2B3370eE501B4a559b57D449569354196457D8Ab;
    address constant CIRCLE = 0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206;
    address constant ROUTER = 0x89659883a9d980925733B0A698F117AAb65ac718;

    function setUp() public {
        vm.etch(EL, type(Token).runtimeCode);
        vm.etch(HY, type(Token).runtimeCode);
        vm.etch(ROUTER, type(Router).runtimeCode);
        vm.etch(CIRCLE, type(Circle).runtimeCode);
        vm.mockCall(address(0x810), bytes(""), abi.encode(true));
        vm.chainId(99801);
        address user = makeAddr("user");
        h = new RoadHandler(new FeeRoad(user, user), user);
        targetContract(address(h));
    }

    /// forge-config: default.invariant.runs = 40
    /// forge-config: default.invariant.depth = 60
    function invariant_only_the_account_is_paid_and_nothing_is_lost() public view {
        FeeRoad r = h.road();
        assertEq(h.stolen(), 0);
        uint256 here = Token(EL).balanceOf(address(r)) + Token(HY).balanceOf(address(r));
        uint256 out = Token(EL).balanceOf(h.out()) + Token(HY).balanceOf(h.out());
        assertEq(here + out + r.moved(), h.put());
        uint256 sum;
        for (uint256 i; i < r.tripCount(); i++) {
            (uint128 a,) = r.trips(i);
            sum += a;
        }
        assertEq(sum, r.moved());
        assertLe(Circle(CIRCLE).credited(h.user()), r.moved());
        assertEq(Token(HY).balanceOf(CIRCLE), Circle(CIRCLE).credited(h.user()));
    }
}
