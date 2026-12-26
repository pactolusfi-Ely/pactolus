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
        road = new FeeRoad(user);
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
        new FeeRoad(user);
        vm.expectRevert(FeeRoad.WrongChain.selector);
        road.push();
        vm.chainId(99901);
        vm.expectRevert(FeeRoad.WrongChain.selector);
        new FeeRoad(user);
        vm.chainId(998);
        address[3] memory bad = [address(0), CIRCLE, 0x2000000000000000000000000000000000000000];
        for (uint256 i; i < 3; i++) {
            vm.expectRevert(FeeRoad.BadAccount.selector);
            new FeeRoad(bad[i]);
        }
    }

    function test_no_native_coin_and_nothing_else() public {
        vm.deal(address(this), 1 ether);
        (bool ok,) = address(road).call{value: 1}("");
        assertFalse(ok);
        (ok,) = address(road).call(abi.encodeWithSignature("transfer(address,uint256)", stranger, 1));
        assertFalse(ok);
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
        FeeRoad road = new FeeRoad(ACCOUNT);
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
    }

    event SendAsset(address indexed coreRecipient, uint64 coreAmount, uint32 destinationDex);

    /// The real router and gateway of Elysium burn the USDC and name the road as the receiver. ArbSys is not there on a fork.
    function test_fork_elysium() public fork("https://testnet-rpc.elysium.kinetiq.xyz") {
        FeeRoad road = new FeeRoad(ACCOUNT);
        vm.prank(ELYSIUM_GATEWAY);
        (bool ok,) = EL.call(abi.encodeWithSignature("bridgeMint(address,uint256)", address(road), 7e6));
        assertTrue(ok);
        vm.mockCall(address(100), abi.encodeWithSignature("sendTxToL1(address,bytes)"), abi.encode(uint256(77)));
        vm.expectCall(address(100), abi.encodePacked(bytes4(keccak256("sendTxToL1(address,bytes)")), abi.encode(GATEWAY)));
        assertEq(road.push(), 7e6);
        assertEq(IERC20(EL).balanceOf(address(road)), 0);
        assertEq(road.moved(), 7e6);
    }
}
