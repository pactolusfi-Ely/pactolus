// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {PactolusVaultV9, PactolusVaultV9Base, PactolusVaultV9Module} from "../../src/PactolusVaultV9.sol";
import {PactolusMathV9} from "../../src/PactolusMathV9.sol";
import {PoolKey, IPoolManager, IStateView} from "../../src/interfaces/IUniswapV4.sol";
import {TickMath} from "../../src/lib/TickMath.sol";
import {OpenCheck} from "./OpenCheck.sol";

/// Vault and module share one storage: where each value is, and that every view answers on the vault's address, wherever
/// its code is. No fork: the pool addresses have no code, nothing here asks them.
contract VaultLayoutV9Test is Test {
    PactolusVaultV9 vault;
    PactolusVaultV9Module m; // the module's functions, on the vault's address
    PactolusVaultV9Module module;
    PactolusVaultV9 impl;
    address owner = makeAddr("owner"); address keeper = makeAddr("keeper"); address next = makeAddr("next");

    function setUp() public {
        module = new PactolusVaultV9Module();
        impl = new PactolusVaultV9(address(module));
        vault = _vault(1e24);
        m = PactolusVaultV9Module(address(vault));
    }

    function _init(uint256 cap) internal returns (PactolusVaultV9Base.Init memory p) {
        p.poolManager = IPoolManager(makeAddr("poolManager"));
        p.stateView = IStateView(makeAddr("stateView"));
        p.key = PoolKey(address(0), makeAddr("token"), 3000, 60, address(0));
        (p.lower, p.upper) = (-600, 600);
        (p.owner, p.keeper, p.feeRecipient, p.creator) = (owner, keeper, makeAddr("recipient"), makeAddr("creator"));
        (p.perfFeeBps, p.creatorShareBps, p.cap, p.timelockDelay) = (1000, 2500, cap, 1 days);
        (p.name, p.symbol) = ("Vault", "V");
        p.seedSqrtPriceX96 = TickMath.getSqrtPriceAtTick(0);
        p.pricer = address(new PactolusMathV9(30));
        p.oracle = address(new OpenCheck());
    }

    function _vault(uint256 cap) internal returns (PactolusVaultV9 v) {
        bytes memory code = abi.encodePacked(hex"3d602d80600a3d3981f3363d3d373d3d3d363d73", impl, hex"5af43d82803e903d91602b57fd5bf3");
        address c;
        assembly ("memory-safe") { c := create(0, add(code, 0x20), mload(code)) }
        v = PactolusVaultV9(payable(c));
        v.initialize(_init(cap));
    }

    /// the word at `slot`, from byte `offset` on, `size` bytes
    function _at(uint256 slot, uint256 offset, uint256 size) internal view returns (uint256) {
        return uint256(vm.load(address(vault), bytes32(slot))) >> (8 * offset) & (size == 32 ? type(uint256).max : (1 << (8 * size)) - 1);
    }

    function _get(string memory name) internal view returns (bytes memory r) {
        bool ok;
        (ok, r) = address(vault).staticcall(abi.encodeWithSignature(string.concat(name, "()")));
        assertTrue(ok, name);
    }

    function _word(string memory name) internal view returns (uint256) {
        bytes memory r = _get(name);
        assertEq(r.length, 32, name);
        return abi.decode(r, (uint256));
    }

    function test_layout() public view {
        assertEq(_at(5, 0, 1), 1); // initialized
        assertEq(_at(5, 1, 20), uint160(address(vault.poolManager())));
        assertEq(_at(7, 0, 32), uint256(vault.poolId()));
        assertEq(_at(9, 0, 20), uint160(vault.currency1()));
        assertEq(_at(10, 20, 4), vault.timelockDelay());
        assertEq(_at(11, 0, 20), uint160(vault.creator()));
        assertEq(_at(12, 0, 20), uint160(vault.pricer()));
        assertEq(_at(13, 0, 20), uint160(owner));
        assertEq(_at(15, 0, 20), uint160(keeper));
        assertEq(_at(16, 0, 20), uint160(vault.feeRecipient()));
        assertEq(_at(17, 0, 32), 1e24); // cap
        assertEq(_at(18, 1, 20), vault.refSqrtPriceX96());
        assertEq(_at(19, 0, 20), vault.anchorSqrtPriceX96());
        assertEq(_at(20, 8, 4), vault.maxRefAge());
        assertEq(_at(20, 26, 4), vault.minRebalanceInterval());
        assertEq(_at(37, 0, 20), vault.recentLowSqrtPriceX96());
        assertEq(_at(38, 0, 20), vault.recentHighSqrtPriceX96());
        assertEq(_at(38, 20, 8), vault.oneSidedAt());
        assertEq(_at(40, 0, 20), uint160(vault.oracle()));
        assertEq(_at(43, 0, 32), 1); // lock
    }

    /// the module writes, the views read, both at the same place
    function test_queuedChanges() public {
        PactolusVaultV9Base.Params memory p = PactolusVaultV9Base.Params(20 minutes, 140, 40, 2 minutes, 400, 45, 5500, 12 minutes);
        address check = address(new OpenCheck());
        uint256 at = block.timestamp + 1 days;
        vm.startPrank(owner);
        m.proposeParams(p);
        m.proposeKeeper(next);
        m.proposePerformanceFee(777);
        m.transferOwnership(next);
        m.proposeFeeRecipient(next);
        m.proposeOracle(check);
        vm.stopPrank();

        assertEq(_get("pendingParams"), abi.encode(p));
        assertEq(_at(26, 0, 4), 20 minutes); assertEq(_at(26, 18, 4), 12 minutes);
        assertEq(_word("paramsReadyAt"), at); assertEq(_at(27, 0, 8), at);
        assertEq(_word("pendingKeeper"), uint160(next)); assertEq(_at(27, 8, 20), uint160(next));
        assertEq(_word("keeperReadyAt"), at); assertEq(_at(28, 0, 8), at);
        assertEq(_word("pendingPerformanceFeeBps"), 777); assertEq(_at(28, 8, 2), 777);
        assertEq(_word("perfFeeReadyAt"), at); assertEq(_at(28, 10, 8), at);
        assertEq(_word("pendingOwner"), uint160(next)); assertEq(_at(14, 0, 20), uint160(next));
        assertEq(_word("ownerReadyAt"), at); assertEq(_at(28, 18, 8), at);
        assertEq(_word("pendingFeeRecipient"), uint160(next)); assertEq(_at(29, 0, 20), uint160(next));
        assertEq(_word("feeRecipientReadyAt"), at); assertEq(_at(29, 20, 8), at);
        assertEq(_word("pendingOracle"), uint160(check)); assertEq(_at(41, 0, 20), uint160(check));
        assertEq(_word("oracleReadyAt"), at); assertEq(_at(41, 20, 8), at);

        vm.warp(at);
        vm.startPrank(owner);
        m.applyParams(); m.applyKeeper(); m.applyFeeRecipient(); m.applyOracle();
        vm.stopPrank();
        vm.prank(next); m.acceptOwnership();
        assertEq(vault.maxRefAge(), 20 minutes); assertEq(vault.minRebalanceInterval(), 12 minutes);
        assertEq(vault.keeper(), next); assertEq(vault.feeRecipient(), next); assertEq(vault.oracle(), check); assertEq(vault.owner(), next);
        assertEq(_word("pendingOwner") + _word("ownerReadyAt") + _word("keeperReadyAt") + _word("oracleReadyAt") + _word("paramsReadyAt"), 0);
    }

    function test_constantsOnTheVaultsAddress() public view {
        assertEq(_word("MAX_PERF_FEE"), 2000);
        assertEq(_word("IMBALANCE_FEE_BPS"), 30);
        assertEq(_word("MAX_IMBALANCE_BPS"), 2000);
        assertEq(_word("MIN_TIMELOCK"), 1 hours);
        assertEq(_word("GRACE"), 3 days);
        assertEq(_word("decimals"), 18);
    }

    /// every view the first V9 vaults had is still there
    function test_everyViewAnswers() public view {
        string[54] memory names = ["name", "symbol", "decimals", "totalSupply", "initialized", "poolManager", "stateView", "poolId", "currency0",
            "currency1", "fee", "tickSpacing", "hooks", "timelockDelay", "rangeWidth", "edgeTicks", "creator", "creatorShareBps", "pricer", "owner",
            "pendingOwner", "keeper", "feeRecipient", "performanceFeeBps", "maxTotalSupply", "paused", "refSqrtPriceX96", "refUpdatedAt",
            "anchorSqrtPriceX96", "anchorAt", "lastRebalance", "maxRefAge", "maxDeviationBps", "maxRefStepBps", "minRefInterval",
            "maxDailyDriftBps", "maxSwapImpactBps", "maxSwapShareBps", "minRebalanceInterval", "lower", "upper", "limitLower", "limitUpper",
            "owed0", "owed1", "creatorOwed0", "creatorOwed1", "accFee0", "accFee1", "recentLowSqrtPriceX96", "recentHighSqrtPriceX96",
            "oneSidedAt", "oneSidedUsed", "oracle"];
        for (uint256 i; i < names.length; i++) assertGe(_get(names[i]).length, 32, names[i]);
        assertEq(m.incomeMode(owner), false);
        assertEq(m.incomeSnap0(owner) + m.incomeSnap1(owner) + m.income0(owner) + m.income1(owner) + m.balanceOf(owner) + m.allowance(owner, next), 0);
        assertEq(vault.module(), address(module));
    }
}
