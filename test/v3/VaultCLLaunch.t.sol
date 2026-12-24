// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;
import "./ExitsCLBase.sol";
import {PactolusCheckV9} from "../../src/PactolusCheckV9.sol";
import {PactolusOracleV9, IPriceFeed} from "../../src/PactolusOracleV9.sol";
import {DeployCL} from "../../script/DeployCL.s.sol";
import {OpenVaultCL} from "../../script/OpenVaultCL.s.sol";
import {DeployExitsCL} from "../../script/DeployExitsCL.s.sol";
import {Vm} from "forge-std/Vm.sol";

/// deploys and wants to be the second key as well (no code yet while it is made)
contract SelfConfirmer { constructor(Vm vm, DeployExitsCL e) { vm.setEnv("CONFIRMER", vm.toString(address(this))); e.run(); } }
/// events of the test itself: a fork's node does not know them
contract OpenVaultPlayed is OpenVaultCL {
    struct Kept { uint256 at; Vm.EthGetLogs log; }
    Kept[] kept; uint256 public most;
    function keep(Vm.Log[] memory l, uint256 at) external { for (uint256 i; i < l.length; i++) { kept.push(); Kept storage k = kept[kept.length - 1]; k.at = at; k.log.emitter = l[i].emitter; k.log.topics = l[i].topics; k.log.data = l[i].data; } }
    function _logs(uint256 a, uint256 b, address from, bytes32[] memory topics) internal view override returns (Vm.EthGetLogs[] memory r) {
        require(b >= a && b - a < 50_000 && b <= vm.getBlockNumber(), "a request too large"); uint256 n; r = new Vm.EthGetLogs[](kept.length);
        for (uint256 i; i < kept.length; i++) { Vm.EthGetLogs memory l = kept[i].log; bool yes = kept[i].at >= a && kept[i].at <= b && l.emitter == from && l.topics.length >= topics.length; for (uint256 k; yes && k < topics.length; k++) yes = l.topics[k] == topics[k]; if (yes) r[n++] = l; }
        assembly ("memory-safe") { mstore(r, n) }
    }
}

/// A USDC/WHYPE vault as it will be launched: made by the scripts' own steps, with the outside feeds behind the second key's price.
/// The feeds are the real ones; once time has been moved, their answers are played.
contract VaultCLLaunchTest is ExitsCLBase {
    DeployCL d; OpenVaultPlayed s; DeployExitsCL e; uint256 born;
    PactolusCheckV9 shared; PactolusCheckV9 own; PactolusOracleV9 oracle; OpenVaultCL.Want w; address second = makeAddr("second"); uint256 usd8;
    bytes constant NO = "a price is missing or the pool is away from it: is keeper/prices.js running?";

    function setUp() public override {
        vm.createSelectFork("https://rpc.elysium.kinetiq.xyz", vm.envOr("CL_FORK_BLOCK", uint256(28900000))); (d, s, e) = (new DeployCL(), new OpenVaultPlayed(), new DeployExitsCL());
        oracle = d.hypeOracle(); P = sp(); usd8 = oracle.assetPrice(P);
        (uint256 agree, uint256 not) = oracle.votes(P); assertEq(agree, 5, "the real feeds, at the real price"); assertEq(not, 0);
        (address[] memory f, uint32[] memory age) = d.hypeFeeds(); PactolusOracleV9 other = new PactolusOracleV9(f, age, true, 18, 6, 150); (agree,) = other.votes(P); assertEq(agree, 0, "the other way round");
        shared = new PactolusCheckV9(owner, second, address(0), 1 days, 15 minutes, 100); d.checkShared(shared, owner, second, keeper);
        own = new PactolusCheckV9(owner, second, address(oracle), 1 days, 15 minutes, 100);
        w = OpenVaultCL.Want(POOL, widthCL(), 1000, BAND, owner, keeper, second, treasury);
        vm.startPrank(owner); fac = new PactolusFactoryCL(RF, WHYPE, address(implCL()), address(shared), owner, 1 days);
        fac.proposePool(address(POOL)); skip_(1 days); fac.applyPool(address(POOL));
        vm.expectRevert("USDC/WHYPE without its outside feeds"); s.described(fac, w, P, "", "");
        fac.proposeOracle(USDC, WHYPE, address(own)); fac.applyOracle();
        born = vm.getBlockNumber(); vm.recordLogs();
        v = fac.createVault(s.described(fac, w, P, "Pactolus HYPE-USDC", "pHYPE-USDC")); vm.stopPrank(); _keep(); m = PactolusVaultCLModule(address(v)); tr = trader();
        for (uint256 i; i < 2; i++) {
            address u = i == 0 ? alice : bob; deal(USDC, u, 1_000_000e6); deal(WHYPE, u, 20_000e18);
            vm.startPrank(u); IERC20(USDC).approve(address(v), type(uint256).max); IERC20(WHYPE).approve(address(v), type(uint256).max); vm.stopPrank();
        }
        e.checkFactory(fac, owner); e.checkConfirmer(fac, confirmer, keeper); (address[] memory c, uint256[] memory q) = e.minimums();
        x = new PactolusExitsCL(IFactoryForExits(address(fac)), c, q, confirmer); e.checkDeployed(x, fac, confirmer);
    }
    function _keep() internal { s.keep(vm.getRecordedLogs(), vm.getBlockNumber()); }
    function _queue(PactolusVaultCLBase.Change what, bytes memory data) internal returns (bytes32 id) { vm.prank(owner); id = m.queue(what, data); _keep(); vm.roll(vm.getBlockNumber() + 60_000); }
    function _changes() internal view returns (uint256) { return s.changes(address(fac), address(v), born); }
    /// the first `n` feeds answer the start's price moved by `bps` (HYPE), now, the others stay silent
    function _feeds(int256 bps, uint256 n) internal {
        (address[] memory f,) = d.hypeFeeds();
        for (uint256 i; i < 5; i++) vm.mockCall(f[i], abi.encodeCall(IPriceFeed.latestRoundData, ()), abi.encode(1, int256(usd8) * (10_000 + bps) / 10_000, 0, i < n ? vm.getBlockTimestamp() : 1, 1));
    }
    function _mark(uint160 p) internal { (address[] memory a, uint160[] memory q) = (new address[](1), new uint160[](1)); (a[0], q[0]) = (address(v), p); vm.prank(second); own.post(a, q, uint64(vm.getBlockTimestamp())); }
    /// second key and feeds both agree with the pool
    function _agree() internal { skip_(1); _mark(sp()); _at(0); }
    /// feeds at the pool's price moved by `bps` more
    function _at(int256 bps) internal { uint256 now_ = oracle.assetPrice(sp()); _feeds(int256(now_ * 10_000 / usd8) - 10_000 + bps, 5); }
    function _open() internal { _agree(); assertEq(s.checkOpen(fac, w), address(v)); vm.prank(owner); v.setCap(1e30); }
    function _slow() internal view returns (bytes32) { return keccak256(abi.encode(v.anchorSqrtPriceX96(), v.recentLowSqrtPriceX96(), v.recentHighSqrtPriceX96())); }

    function test_opening_checks() public {
        vm.expectRevert(NO); s.checkOpen(fac, w); _feeds(0, 5); vm.expectRevert(NO); s.checkOpen(fac, w); _feeds(0, 0); _mark(P); vm.expectRevert(NO); s.checkOpen(fac, w); // each of the two alone
        assertEq(v.oracle(), address(own)); assertTrue(fac.official(address(v))); assertEq(v.maxTotalSupply(), 0); _feeds(0, 5); s.checkOpen(fac, w);
        OpenVaultCL.Want memory q = w;
        q.width = 2400 + widthCL(); vm.expectRevert("no official vault for this pool and width"); s.checkOpen(fac, q); q.width = widthCL();
        q.keeper = bob; vm.expectRevert("another keeper"); s.checkOpen(fac, q); q.keeper = keeper;
        q.feeRecipient = bob; vm.expectRevert("another fee or fee recipient"); s.checkOpen(fac, q); q.feeRecipient = treasury;
        q.feeBps = 900; vm.expectRevert("another fee or fee recipient"); s.checkOpen(fac, q); q.feeBps = 1000;
        q.bandBps = 200; vm.expectRevert("another band"); s.checkOpen(fac, q); q.bandBps = BAND;
        q.signer = bob; vm.expectRevert("no second key"); s.checkOpen(fac, q); q.signer = second;
        q.owner = bob; vm.expectRevert("not made by or not owned by the owner"); s.checkOpen(fac, q); vm.expectRevert("no second key"); s.described(fac, q, P, "", ""); q.owner = owner;
        q.pool = RAMPOOL; vm.expectRevert("no official vault for this pool and width"); s.checkOpen(fac, q); vm.expectRevert("a token without an outside price"); s.described(fac, q, P, "", ""); q.pool = POOL;
        vm.prank(owner); fac.setOfficial(address(v), false); vm.expectRevert("no official vault for this pool and width"); s.checkOpen(fac, w); vm.prank(owner); fac.setOfficial(address(v), true);
        uint256 z = vm.snapshotState(); vm.prank(owner); own.removeSigner(); vm.expectRevert("no second key"); s.checkOpen(fac, w); vm.revertToState(z);
        z = vm.snapshotState(); vm.prank(owner); v.setCap(1); vm.expectRevert("not empty or already open"); s.checkOpen(fac, w); vm.prank(owner); v.setCap(1e30); depBalanced(alice, 1e18); vm.prank(owner); v.setCap(0); vm.expectRevert("not empty or already open"); s.checkOpen(fac, w); vm.revertToState(z);
        z = vm.snapshotState(); change(PactolusVaultCLBase.Change.Oracle, abi.encode(address(shared))); vm.expectRevert("another price check"); s.checkOpen(fac, w); vm.revertToState(z);
        z = vm.snapshotState(); change(PactolusVaultCLBase.Change.Keeper, abi.encode(second)); vm.expectRevert("another keeper"); s.checkOpen(fac, w); q.keeper = second; vm.expectRevert("no second key"); s.checkOpen(fac, q); vm.revertToState(z);
        z = vm.snapshotState(); change(PactolusVaultCLBase.Change.Owner, abi.encode(bob)); vm.expectRevert("not made by or not owned by the owner"); s.checkOpen(fac, w); vm.revertToState(z);
        // each value counts on its own
        bytes4[4] memory slow = [v.refSqrtPriceX96.selector, v.anchorSqrtPriceX96.selector, v.recentLowSqrtPriceX96.selector, v.recentHighSqrtPriceX96.selector];
        for (uint256 i; i < 8; i++) { vm.mockCall(address(v), abi.encodeWithSelector(slow[i / 2]), abi.encode(shift(P, 250, i % 2 == 0))); vm.expectRevert("the vault started far from today's price: wait until its slow prices have followed, or make another"); s.checkOpen(fac, w); vm.clearMockedCalls(); _feeds(0, 5); }
        vm.mockCall(address(v), abi.encodeWithSelector(v.pool.selector), abi.encode(RAMPOOL)); vm.expectRevert("another pool or width"); s.checkOpen(fac, w); vm.clearMockedCalls();
        vm.mockCall(address(v), abi.encodeWithSelector(v.owner.selector), abi.encode(bob)); vm.expectRevert("not made by or not owned by the owner"); s.checkOpen(fac, w); vm.clearMockedCalls(); _feeds(0, 5); s.checkOpen(fac, w);
        z = vm.snapshotState(); vm.prank(owner); fac.transferOwnership(bob); change(PactolusVaultCLBase.Change.Owner, abi.encode(bob)); vm.startPrank(bob); fac.acceptOwnership(); m.acceptOwnership(); vm.stopPrank(); // made by another owner
        assertEq(v.owner(), bob); assertEq(fac.owner(), bob); q.keeper = keeper; q.owner = bob; vm.expectRevert("not made by or not owned by the owner"); s.checkOpen(fac, q); vm.revertToState(z);
        tr.pushTo(shift(P, 250, true)); _agree(); vm.expectRevert("the vault started far from today's price: wait until its slow prices have followed, or make another"); s.checkOpen(fac, w); // a wrong start, not a wrong price now
    }
    function test_the_shared_check_must_be_the_one_of_v9() public {
        vm.expectRevert("CHECK: another owner or second key"); d.checkShared(shared, owner, bob, keeper); vm.expectRevert("CHECK: another owner or second key"); d.checkShared(shared, bob, second, keeper);
        vm.expectRevert("CHECK: other settings"); d.checkShared(own, owner, second, keeper); vm.expectRevert("signer: has another role"); d.checkShared(shared, owner, second, second); vm.expectRevert("signer: has another role"); d.checkShared(shared, second, second, keeper);
    }
    /// three limits at once: 1% from the second key's price, 1.5% from three feeds, the vault's own band from the reference
    function test_second_key_feeds_and_the_vaults_band() public {
        _open(); depBalanced(alice, 100e18); uint256 u = usdc(1e18);
        for (uint256 i; i < 2; i++) {
            int256 side = i == 0 ? int256(1) : int256(-1);
            _at(side * 145); depBalanced(bob, 1e18); v.compound(); _at(side * 160);
            vm.prank(bob); vm.expectRevert(PactolusOracleV9.OracleDisagrees.selector); v.deposit(u, 1e18, 0, bob); vm.expectRevert(PactolusOracleV9.OracleDisagrees.selector); v.compound();
            vm.startPrank(keeper); vm.expectRevert(PactolusOracleV9.OracleDisagrees.selector); v.rebalance(); vm.expectRevert(PactolusOracleV9.OracleDisagrees.selector); v.redeploy(); vm.stopPrank();
        }
        _feeds(0, 3); depBalanced(bob, 1e18); _feeds(0, 2); vm.expectRevert(PactolusOracleV9.OracleDisagrees.selector); v.compound(); // two silent ones may be missing, not three
        // the pool, the second key and the feeds have moved together: only the vault's own band is left
        tr.pushTo(shift(P, BAND - 5, true)); _agree(); v.compound(); tr.pushTo(shift(P, BAND + 5, true)); _agree(); vm.expectRevert(PactolusVaultCLBase.PriceDeviation.selector); v.compound();
    }
    /// what a reference costs with the feeds behind it, and that too little gas never passes for a no of the check
    function test_gas_of_a_reference_is_never_too_little_unnoticed() public {
        _open(); depBalanced(alice, 100e18); tr.pushTo(shift(P, 40, false)); skip_(10 minutes); _agree(); uint160 r = shift(P, 30, false); uint256 z = vm.snapshotState(); uint256 g = gasleft(); vm.prank(keeper); v.postReferencePrice(r); g -= gasleft(); bytes32 done = _slow(); vm.revertToState(z); bytes32 before = _slow(); assertTrue(done != before);
        console2.log("gas of a reference with the feeds", g); uint256 went;
        for (uint256 k = 60_000; k < 500_000; k += 1_500) {
            z = vm.snapshotState(); vm.prank(keeper); try v.postReferencePrice{gas: k}(r) { went++; assertEq(_slow(), done, "all of it or nothing"); } catch {} vm.revertToState(z);
        }
        assertGt(went, 0);
    }
    /// a fall during which feeds and second key say no from its start: orders sell as if they had said yes
    function test_orders_sell_while_the_feeds_refuse() public {
        _open(); depBalanced(alice, 100e18); depBalanced(bob, 50e18); vm.prank(bob); v.approve(address(x), type(uint256).max); vm.prank(alice); v.approve(address(x), type(uint256).max);
        uint256 z = vm.snapshotState(); uint256[2] memory got; uint256[2] memory at_;
        for (uint256 i; i < 2; i++) {
            (got[i], at_[i]) = _fall(i == 1);
            vm.revertToState(z); z = vm.snapshotState();
        }
        assertEq(at_[0], at_[1]); assertGt(got[0], 0); assertEq(got[0], got[1], "to the last cent");
    }
    function _fall(bool no) internal returns (uint256 got, uint256 when) {
        uint256 q = v.balanceOf(bob); uint160 line = shift(P, 300, false); vm.prank(bob); uint256 id = x.place(address(v), q, 0, line, false, 200, 0, 0, 5 minutes, false); uint256 t0 = vm.getBlockTimestamp(); bytes32 h;
        for (uint256 i = 1; i < 120 && when == 0; i++) {
            uint160 mk = shift(P, i < 60 ? i * 10 : 600, false); tr.pushTo(mk); if (no) _feeds(0, 5); else _agree(); round_(mk, no ? 61 : 60);
            if (no && i == 20) h = _slow();
            if (no && i > 20) { assertEq(_slow(), h, "slow prices wait"); (bool ok, bytes4 why) = own.passes(address(v), sp()); assertFalse(ok); why; vm.expectRevert(); v.compound(); }
            vm.prank(keeper); try x.arm(id) {} catch {} if (armedAt(id) != 0 && i > 40) yes(id);
            vm.prank(keeper); try x.fire(id) returns (uint256 o0, uint256 o1) { (got, when) = (o0 + o1, vm.getBlockTimestamp() - t0); } catch {}
        }
    }

    /// what is announced and may still happen is listed, and nothing else; whatever the number of blocks since
    function test_announced_changes_are_listed_before_the_opening() public {
        assertEq(_changes(), 0); bytes memory bad = "FROM_BLOCK is later than the vault, or the RPC does not give old events";
        vm.roll(born + 1); vm.expectRevert(bad); s.changes(address(fac), address(v), born + 1); vm.expectRevert(bad); s.changes(address(fac), address(v), born + 100); vm.expectRevert(bad); s.changes(address(fac), bob, born); assertEq(s.changes(address(fac), address(v), born - 170_000), 0); for (uint256 i = 49_998; i < 50_003; i++) assertEq(s.changes(address(fac), address(v), born - i), 0, "no block is left out");
        bytes32 a = _queue(PactolusVaultCLBase.Change.Keeper, abi.encode(bob)); assertEq(_changes(), 1); skip_(1 hours);
        bytes32 b = _queue(PactolusVaultCLBase.Change.PerformanceFee, abi.encode(uint256(1500))); assertEq(_changes(), 2); skip_(1 hours);
        assertEq(_queue(PactolusVaultCLBase.Change.Keeper, abi.encode(bob)), a); assertEq(_changes(), 2, "announced again is still one"); _queue(PactolusVaultCLBase.Change.Owner, abi.encode(bob)); assertEq(_changes(), 3);
        vm.prank(owner); m.cancel(a); _keep(); assertEq(_changes(), 2); skip_(1 days - 1 hours); vm.prank(owner); m.execute(PactolusVaultCLBase.Change.PerformanceFee, abi.encode(uint256(1500))); assertEq(m.readyAt(b), 0); assertEq(_changes(), 1);
        bytes32 o = keccak256(abi.encode(PactolusVaultCLBase.Change.Owner, abi.encode(bob))); uint256 end = m.readyAt(o) + 3 days; vm.warp(end); assertEq(_changes(), 1, "the last moment"); uint256 z = vm.snapshotState(); vm.prank(owner); m.execute(PactolusVaultCLBase.Change.Owner, abi.encode(bob)); vm.revertToState(z);
        vm.warp(end + 1); assertEq(_changes(), 0); vm.prank(owner); vm.expectRevert(PactolusVaultCLBase.NotReady.selector); m.execute(PactolusVaultCLBase.Change.Owner, abi.encode(bob));
    }
    /// the live factory of V9, whose keeper and fee recipient the script takes over
    function _v9(address o, address k, address r) internal { address a = 0x37CC8642cD80d6a35b98A985A4D98600CB3058BC; vm.mockCall(a, abi.encodeWithSignature("owner()"), abi.encode(o)); vm.mockCall(a, abi.encodeWithSignature("keeper()"), abi.encode(k)); vm.mockCall(a, abi.encodeWithSignature("feeRecipient()"), abi.encode(r)); }
    function _env() internal {
        vm.setEnv("FACTORY", vm.toString(address(fac))); vm.setEnv("POOL", vm.toString(address(POOL))); vm.setEnv("SIGNER", vm.toString(second)); vm.setEnv("WIDTH", vm.toString(widthCL())); vm.setEnv("BAND_BPS", vm.toString(uint256(BAND)));
        _v9(owner, keeper, treasury);
        vm.setEnv("FROM_BLOCK", vm.toString(born)); vm.setEnv("OPEN_CHANGES", "0"); vm.setEnv("DOLLARS", "1000"); vm.setEnv("ANOTHER", "0"); vm.setEnv("SEED", vm.toString(P)); vm.setEnv("NAME", "a"); vm.setEnv("SYMBOL", "b"); vm.setEnv("FIRST", vm.toString(address(0))); vm.setEnv("LATER", "0");
    }
    /// the runs of the opening, as they are made. The script takes everything from the environment, which all tests share: one test
    function test_the_opening() public {
        _env(); _agree(); uint256 z = vm.snapshotState();
        // one vault for a pool and width, unless another is wanted
        vm.setEnv("DOLLARS", "0"); bytes memory one = "there is a vault for this pool and width already: pass DOLLARS to open it, or ANOTHER=1 to make one more"; vm.expectRevert(one); s.run(); vm.setEnv("DOLLARS", ""); vm.expectRevert(one); s.run(); vm.setEnv("DOLLARS", "0");
        vm.setEnv("ANOTHER", "1"); vm.expectRevert(PactolusFactoryCL.NotOwner.selector); s.run(); vm.stopBroadcast(); vm.setEnv("ANOTHER", "0"); assertEq(fac.vaultCount(), 1);
        vm.setEnv("WIDTH", vm.toString(widthCL() + 400)); vm.expectRevert(PactolusFactoryCL.NotOwner.selector); s.run(); vm.stopBroadcast(); vm.setEnv("DOLLARS", "1000"); vm.expectRevert("no official vault for this pool and width"); s.run(); vm.setEnv("WIDTH", vm.toString(widthCL())); // no vault of that width: it goes on to make one, or finds none to open
        // another keeper or fee recipient than V9 has, whatever is typed in
        vm.setEnv("KEEPER", vm.toString(keeper)); _v9(owner, bob, treasury); vm.expectRevert("another keeper"); s.run(); _v9(owner, keeper, bob); vm.expectRevert("another fee or fee recipient"); s.run(); bytes memory v9 = "V9's factory has another owner, or no keeper or fee recipient";
        _v9(bob, keeper, treasury); vm.expectRevert(v9); s.run(); _v9(owner, address(0), treasury); vm.expectRevert(v9); s.run(); _v9(owner, keeper, address(0)); vm.expectRevert(v9); s.run(); _v9(owner, keeper, treasury);
        // announced changes stop it
        bytes32 id = _queue(PactolusVaultCLBase.Change.PerformanceFee, abi.encode(uint256(1500))); _agree(); bytes memory no = "changes of the vault are announced: read them above, cancel them or pass their number as OPEN_CHANGES";
        vm.expectRevert(no); s.run(); vm.setEnv("OPEN_CHANGES", "2"); vm.expectRevert(no); s.run(); vm.setEnv("OPEN_CHANGES", "1"); vm.expectRevert("run as OWNER"); s.run(); vm.stopBroadcast(); vm.setEnv("OPEN_CHANGES", "0"); vm.expectRevert(no); s.run(); assertEq(v.maxTotalSupply(), 0);
        vm.prank(owner); m.cancel(id); vm.expectRevert("run as OWNER"); s.run(); vm.stopBroadcast();
        // first deposit too large. Afterwards: made by whom?
        vm.setEnv("DOLLARS", "2001"); vm.expectRevert("the first deposit comes before the cap for everybody: DOLLARS is too much for it"); s.run(); vm.setEnv("DOLLARS", "1000"); _first(1_000, false);
        vm.expectRevert("name the wallet of the first deposit as FIRST, or pass LATER=1 if the vault is open already"); s.run(); vm.setEnv("FIRST", vm.toString(bob)); vm.expectRevert("FIRST does not hold the first deposit: somebody else came first"); s.run();
        vm.setEnv("FIRST", vm.toString(house)); vm.expectRevert("run as OWNER"); s.run(); vm.stopBroadcast(); vm.setEnv("FIRST", vm.toString(address(0))); vm.setEnv("LATER", "1"); vm.expectRevert("run as OWNER"); s.run(); vm.stopBroadcast(); vm.revertToState(z);
    }
    address house = makeAddr("house"); // the wallet of the first deposit: not the owner
    /// what the second run sends, and the first deposit as the site makes it: only into an empty vault, and not for far fewer shares than HYPE goes in
    function _first(uint256 dollars, bool capOnly) internal { (uint256 cap,,) = s.firstCap(v, dollars); vm.prank(owner); v.setCap(cap); if (!capOnly) { assertEq(v.totalSupply(), 0); _house(dollars, 0); } }
    function _house(uint256 dollars, bytes4 err) internal {
        (, uint256 u, uint256 h) = s.firstCap(v, dollars); deal(USDC, house, u); vm.deal(house, h); vm.startPrank(house); IERC20(USDC).approve(address(v), u);
        if (err != 0) vm.expectRevert(err); v.deposit{value: h}(u, h, h * 9 / 10, house); vm.stopPrank();
    }
    function _raise(uint256 dollars) internal returns (uint256 allowed) { uint256 cap = s.capFor(v, dollars); vm.prank(owner); v.setCap(cap); allowed = s.allows(address(v)); }
    function _worth() internal view returns (uint256) { (uint256 a, uint256 b) = v.getTotalAmounts(); return s.usd(v, a, b) / 1e6; }
    /// everybody puts in as much as the cap lets them
    function _fill() internal returns (uint256 dollars) { for (uint256 q = 128e18; q > 1e15; q /= 2) for (uint256 i; i < 3; i++) { (uint256 a, uint256 b) = v.getTotalAmounts(); uint256 u = q * a / b; deal(USDC, bob, u); deal(WHYPE, bob, q); vm.prank(bob); try v.deposit(u, q, 0, bob) {} catch {} } return _worth(); }

    function test_the_cap_counts_dollars_after_the_first_deposit() public {
        _agree(); s.checkOpen(fac, w); _first(1_000, false);
        assertApproxEqRel(_worth(), 1_000, 0.01e18); assertApproxEqRel(v.totalSupply() * 11 / 10, v.maxTotalSupply(), 0.001e18); assertEq(v.balanceOf(house) + 1_000, v.totalSupply()); assertEq(s.checkVault(fac, w), address(v)); vm.expectRevert("not empty or already open"); s.checkOpen(fac, w);
        uint256 u = usdc(1e18); vm.prank(bob); vm.expectRevert(PactolusVaultCLBase.CapExceeded.selector); v.deposit(u, 1e18, 0, bob); // nobody else yet
        vm.expectRevert("the vault holds too little for this cap: add to the first deposit, or raise it in steps"); s.capFor(v, 51_000);
        assertApproxEqAbs(_raise(25_000), 25_000, 2); uint256 all = _fill(); assertApproxEqRel(all, 25_000, 0.01e18); assertLe(all, 25_001);
        assertApproxEqAbs(_raise(10_000), 10_000, 2); vm.prank(bob); vm.expectRevert(PactolusVaultCLBase.CapExceeded.selector); v.deposit(u, 1e18, 0, bob); // lower than what is in it: closed
    }
    /// somebody comes between any two steps of the opening, with dust, with gifts, or with money of their own
    function test_nobody_gains_room_by_coming_first() public {
        _agree(); uint256 z = vm.snapshotState(); bytes memory little = "the vault holds too little for this cap: add to the first deposit, or raise it in steps";
        // why one deposit comes first: the cap counts shares, and what one is worth is only settled once something is in the vault
        (uint256 cap,,) = s.firstCap(v, 1_000); vm.prank(owner); v.setCap(cap * 25); _dust(); assertGt(s.allows(address(v)), 250_000, "why one deposit comes first"); vm.revertToState(z); z = vm.snapshotState();
        // dust and a gift between the first cap and the first deposit: that one is refused, and so is everything after it
        _first(1_000, true); _dust(); _house(1_000, PactolusVaultCLBase.Slippage.selector); vm.expectRevert(little); s.capFor(v, 10_000);
        vm.prank(bob); IERC20(USDC).transfer(address(v), 600e6); vm.expectRevert("a share is worth far more than one of a new vault: was somebody there before the first deposit? Make another"); s.capFor(v, 10_000);
        // the way on: close it, take its mark away, make another
        address old = address(v); vm.startPrank(owner); v.setCap(0); fac.setOfficial(old, false); v = fac.createVault(s.described(fac, w, P, "a", "b")); vm.stopPrank(); assertTrue(address(v) != old && fac.vaultFor(address(POOL), widthCL()) == address(v)); _agree(); s.checkOpen(fac, w); _first(1_000, false); assertApproxEqAbs(_raise(10_000), 10_000, 2);
        uint256 q = v.balanceOf(house); vm.prank(house); v.withdraw(q, 0, 0, house, true); v = PactolusVaultCL(payable(old)); uint256 b = v.balanceOf(bob); vm.prank(bob); v.withdraw(b, 0, 0, bob, false); // closed or not, everybody gets out
        vm.revertToState(z); _agree(); z = vm.snapshotState();
        // dust without a gift changes nothing
        _first(1_000, true); vm.prank(bob); v.deposit(10e6, 1e15, 0, bob); _house(1_000, 0); assertApproxEqAbs(_raise(25_000), 25_000, 2); vm.revertToState(z); z = vm.snapshotState();
        // a stranger fills the small cap with an ordinary deposit: no room for the first deposit, nobody else in, and with room for both the vault goes on as planned
        _first(1_000, true); uint256 room = v.maxTotalSupply(); { uint256 u = usdc(room) * 2; vm.prank(bob); v.deposit(u, room, 0, bob); } _house(1_000, PactolusVaultCLBase.CapExceeded.selector); uint256 his = _worth(); assertLt(his, 1_200);
        assertApproxEqAbs(_raise(his + 1_100), his + 1_100, 3); _house(1_000, 0); assertApproxEqAbs(_raise(10_000), 10_000, 2); assertApproxEqRel(_worth(), his + 1_000, 0.03e18); vm.revertToState(z); z = vm.snapshotState();
        // after the first deposit: a gift before the cap is worked out is counted, after it a gift of the size of the deposit is needed to double the room, and it is lost
        _first(1_000, false); vm.prank(bob); IERC20(USDC).transfer(address(v), 7e6); assertApproxEqAbs(_raise(25_000), 25_000, 2);
        vm.prank(bob); IERC20(USDC).transfer(address(v), 7e6); assertLt(s.allows(address(v)), 25_200); vm.prank(bob); IERC20(USDC).transfer(address(v), 1_000e6); assertApproxEqRel(s.allows(address(v)), 50_000, 0.02e18);
        assertApproxEqAbs(_raise(25_000), 25_000, 2, "worked out again"); assertGt(_worth(), 1_990, "the gift belongs to the first deposit now");
    }
    /// the market goes `ticks` away over hours (more: HYPE falls), and reference, second key and feeds go with it
    function _far(int24 ticks) internal {
        (, int24 t0) = v.sqrtPrice(); uint256 n = uint256(int256(ticks < 0 ? -ticks : ticks)) / 30 + 1; uint160 p;
        for (uint256 i = 1; i <= n; i++) { p = TickMath.getSqrtPriceAtTick(int24(t0 + int256(ticks) * int256(i) / int256(n))); tr.pushTo(p); _agree(); round_(p, 119); }
        for (uint256 i; i < 40; i++) { _agree(); round_(p, 59); } _agree(); assertTrue(CLMath.within(v.refSqrtPriceX96(), p, 10), "the reference has followed");
    }
    /// first deposit and cap in dollars, whatever the mix of the two tokens is where the market stands in the range
    function test_the_cap_counts_dollars_far_from_the_middle() public {
        _agree(); uint256 z = vm.snapshotState(); int24[4] memory at_ = [int24(30), -30, 45, -45];
        for (uint256 i; i < 4; i++) {
            // the first deposit made in the middle, the cap set later, after a move
            _first(1_000, false); _far(widthCL() * at_[i] / 100); assertApproxEqAbs(_raise(10_000), 10_000, 2); uint256 all = _fill(); assertApproxEqRel(all, 10_000, 0.02e18); assertLe(all, 10_001); vm.revertToState(z); z = vm.snapshotState(); _agree();
            // everybody has left, and the vault is opened again where the market is now: also with the price a little off when the deposit arrives
            _far(widthCL() * at_[i] / 100); (, uint256 u, uint256 h) = s.firstCap(v, 1_000); console2.log("percent of the width from the middle (more: HYPE down), USDC and HYPE of 1,000 dollars", vm.toString(at_[i]), u / 1e6, h / 1e15);
            _first(1_000, false); assertApproxEqRel(_worth(), 1_000, 0.01e18); assertApproxEqAbs(_raise(10_000), 10_000, 2); vm.revertToState(z); z = vm.snapshotState(); _agree();
        }
    }
    /// a deposit in the vault's own mix is taken at once wherever the market is in the range. One token alone waits until the slow price has come near
    function test_deposits_after_a_large_move() public {
        _open(); depBalanced(alice, 100e18); uint256 z = vm.snapshotState();
        for (uint256 i; i < 2; i++) {
            _far((i == 0 ? int24(1) : -1) * (widthCL() * 35 / 100 - 10)); (uint256 a, uint256 b) = v.getTotalAmounts(); uint256 n = v.totalSupply(); uint256 q = v.balanceOf(bob); dep(bob, a / 20, b / 20); assertApproxEqRel(v.balanceOf(bob) - q, n / 20, 0.001e18, "in the vault's mix");
            uint256[2] memory days_; uint160 p = sp();
            for (uint256 h; h < 24 * 15 && (days_[0] == 0 || days_[1] == 0); h++) {
                for (uint256 k; k < 2; k++) if (days_[k] == 0) { uint256 y = vm.snapshotState(); uint256 w5 = _worth() / 20; bytes memory one = abi.encodeCall(v.deposit, (k == 0 ? w5 * 1e6 : 0, k == 1 ? w5 * 1e24 / s.usd(v, 0, 1e18) : 0, 0, bob)); vm.prank(bob); (bool ok,) = address(v).call(one); vm.revertToState(y); if (ok) days_[k] = h + 1; }
                for (uint256 k; k < 6; k++) { _agree(); round_(p, 599); }
            }
            assertTrue(days_[0] != 0 && days_[1] != 0, "in the end both"); console2.log(i == 0 ? "HYPE down: hours until USDC alone, HYPE alone" : "HYPE up: hours until USDC alone, HYPE alone", days_[0] - 1, days_[1] - 1); vm.revertToState(z); z = vm.snapshotState();
        }
    }
    function _dust() internal { vm.startPrank(bob); v.deposit(10e6, 1e6, 0, bob); IERC20(USDC).transfer(address(v), 656e4); vm.stopPrank(); }
    /// stop orders: the second key has no other role, today or announced, at the factory, its checks or any vault
    function test_the_second_key_of_orders_has_no_other_role() public {
        bytes memory k = "confirmer: also a keeper"; bytes memory o = "confirmer: also an owner"; bytes memory p = "confirmer: also posts prices"; address z = makeAddr("z"); uint256 t = vm.snapshotState();
        vm.expectRevert("confirmer: missing"); e.checkConfirmer(fac, address(0), keeper); vm.expectRevert("confirmer: a contract, not a key"); e.checkConfirmer(fac, address(v), keeper); vm.expectRevert(k); e.checkConfirmer(fac, confirmer, address(0));
        vm.expectRevert(k); e.checkConfirmer(fac, keeper, keeper); vm.expectRevert(k); e.checkConfirmer(fac, z, z); vm.expectRevert(k); e.checkConfirmer(fac, keeper, z); vm.expectRevert(o); e.checkConfirmer(fac, owner, keeper); vm.expectRevert(p); e.checkConfirmer(fac, second, keeper);
        // each place alone: the vault's own owner, one it is handed to, and the keys of four checks
        vm.mockCall(address(fac), abi.encodeWithSelector(fac.owner.selector), abi.encode(z)); vm.expectRevert(o); e.checkConfirmer(fac, owner, keeper); vm.expectRevert(o); e.checkConfirmer(fac, z, keeper); vm.clearMockedCalls();
        change(PactolusVaultCLBase.Change.Owner, abi.encode(z)); vm.expectRevert(o); e.checkConfirmer(fac, z, keeper); vm.revertToState(t); t = vm.snapshotState();
        address[2] memory c = [address(shared), address(own)];
        for (uint256 i; i < 2; i++) { vm.prank(owner); PactolusCheckV9(c[i]).proposeSigner(z); vm.expectRevert(p); e.checkConfirmer(fac, z, keeper); skip_(1 days); vm.prank(owner); PactolusCheckV9(c[i]).applySigner(); vm.expectRevert(p); e.checkConfirmer(fac, z, keeper); e.checkConfirmer(fac, confirmer, keeper); vm.revertToState(t); t = vm.snapshotState(); }
        address other = address(new PactolusCheckV9(owner, z, address(0), 1 days, 15 minutes, 100)); vm.prank(owner); fac.proposeOracle(USDC, WHYPE, other); vm.expectRevert(p); e.checkConfirmer(fac, z, keeper); skip_(1 days); vm.prank(owner); fac.applyOracle(); assertEq(v.oracle(), address(own)); vm.expectRevert(p); e.checkConfirmer(fac, z, keeper); vm.revertToState(t); t = vm.snapshotState();
        other = address(new PactolusCheckV9(owner, z, address(0), 1 days, 15 minutes, 100)); change(PactolusVaultCLBase.Change.Oracle, abi.encode(other)); assertEq(fac.checkFor(USDC, WHYPE), address(own)); vm.expectRevert(p); e.checkConfirmer(fac, z, keeper); vm.revertToState(t);
        // a vault on another pair: the check of that pair counts too
        other = address(new PactolusCheckV9(owner, z, address(0), 1 days, 15 minutes, 100)); vm.mockCall(address(v), abi.encodeWithSelector(v.token0.selector), abi.encode(address(1))); vm.mockCall(address(fac), abi.encodeCall(fac.checkFor, (address(1), WHYPE)), abi.encode(other)); vm.expectRevert(p); e.checkConfirmer(fac, z, keeper); vm.clearMockedCalls(); e.checkConfirmer(fac, z, keeper);
        // no vault yet: the factory's two checks alone
        PactolusFactoryCL g = new PactolusFactoryCL(RF, WHYPE, fac.implementation(), address(shared), owner, 1 days); e.checkConfirmer(g, z, keeper); vm.expectRevert(p); e.checkConfirmer(g, second, keeper); vm.startPrank(owner); g.proposeOracle(USDC, WHYPE, other); g.applyOracle(); vm.stopPrank(); vm.expectRevert(p); e.checkConfirmer(g, z, keeper);
        // one check without a key, after it was taken away
        vm.prank(owner); own.removeSigner(); e.checkConfirmer(fac, z, keeper); vm.expectRevert(p); e.checkConfirmer(fac, second, keeper);
    }
    function test_the_factory_of_orders() public {
        PactolusFactoryCL none = PactolusFactoryCL(makeAddr("none")); vm.expectRevert("factory: no code"); e.checkFactory(none, owner); vm.expectRevert("factory: unexpected owner"); e.checkFactory(fac, bob);
        bytes memory other = "factory: other pool factory or wrapped token"; address impl = fac.implementation();
        PactolusFactoryCL g = new PactolusFactoryCL(IRamsesV3Factory(address(POOL)), WHYPE, impl, address(shared), owner, 1 days); vm.expectRevert(other); e.checkFactory(g, owner); g = new PactolusFactoryCL(RF, USDC, impl, address(shared), owner, 1 days); vm.expectRevert(other); e.checkFactory(g, owner); g = new PactolusFactoryCL(RF, WHYPE, impl, address(shared), owner, 1 days); e.checkFactory(g, owner);
        vm.mockCall(address(fac), abi.encodeCall(fac.creatorOf, (address(1))), abi.encode(owner)); vm.expectRevert("factory: accepts unknown vaults"); e.checkFactory(fac, owner); vm.clearMockedCalls(); vm.mockCall(address(fac), abi.encodeCall(fac.creatorOf, (address(v))), abi.encode(0)); vm.expectRevert("factory: does not know its own vault"); e.checkFactory(fac, owner); vm.clearMockedCalls();
        vm.prank(owner); fac.transferOwnership(bob); vm.expectRevert("factory: a new owner is announced"); e.checkFactory(fac, owner);
        (address[] memory c, uint256[] memory q) = e.minimums(); assertEq(c[0], USDC); assertEq(q[0], 5e6); assertEq(c[1], WHYPE); assertEq(q[1], 0.08 ether); bytes memory bad = "deployed with other values";
        vm.expectRevert(bad); e.checkDeployed(x, fac, bob); vm.expectRevert(bad); e.checkDeployed(x, g, confirmer); q[0]++; PactolusExitsCL y = new PactolusExitsCL(IFactoryForExits(address(fac)), c, q, confirmer); vm.expectRevert(bad); e.checkDeployed(y, fac, confirmer); q[0]--; q[1]--; y = new PactolusExitsCL(IFactoryForExits(address(fac)), c, q, confirmer); vm.expectRevert(bad); e.checkDeployed(y, fac, confirmer);
    }
    /// the deployment itself, as it is run
    function test_the_deployment_of_orders() public {
        vm.setEnv("FACTORY", vm.toString(address(fac))); vm.setEnv("OWNER", vm.toString(owner)); vm.setEnv("KEEPER", vm.toString(keeper)); vm.setEnv("CONFIRMER", vm.toString(confirmer)); PactolusExitsCL y = e.run(); assertEq(y.confirmer(), confirmer); assertEq(address(y.factory()), address(fac)); vm.setEnv("CONFIRMER", vm.toString(second)); vm.expectRevert("confirmer: also posts prices"); e.run(); vm.setEnv("OWNER", vm.toString(bob)); vm.expectRevert("factory: unexpected owner"); e.run(); vm.setEnv("OWNER", vm.toString(owner)); vm.expectRevert("confirmer: also the deployer"); new SelfConfirmer(vm, e);
    }
}
