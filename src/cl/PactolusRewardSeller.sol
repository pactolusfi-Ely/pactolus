// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "../interfaces/IUniswapV3.sol";
import {PactolusMathV9} from "../PactolusMathV9.sol";
import {PoolAverage} from "./PoolAverage.sol";
import {IRamsesV3Pool, IRamsesV3Factory} from "./IRamsesV3.sol";

interface IVaultCL {
    function math() external view returns (PactolusMathV9);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function keeper() external view returns (address);
    function feeRecipient() external view returns (address);
    function performanceFeeBps() external view returns (uint16);
    function rewardSeller() external view returns (address);
}

interface IRewardSellerCL {
    function vault() external view returns (address);
    function token() external view returns (address);
    function out() external view returns (address);
}

/// @title PactolusRewardSeller
/// @notice Takes one vault's reward tokens (RAM), sells them for one of the vault's tokens and passes the proceeds on.
///         No owner and no settings that can change. It holds rewards only, never deposits; if anything here fails, the
///         vault does not notice.
///
///         - Minimum price: sales go through one fixed pool, at most SLIP_BPS below a slow price anchor that follows
///           the pool's 30-minute average by at most DRIFT_BPS per day. The swap stops at that price; the rest waits
///           for later. Pushing the thin market down for a moment therefore stops sales instead of making them cheap,
///           and does not move the anchor.
///         - Proceeds, after the vault's performance fee, reach the vault evenly over DRIP. Every deposit makes the vault
///           collect what is due first, so new shares have no part in it.
///         - No sale while the market's swap fee is above maxSwapFee. The tokens wait here.
///         - If the owner gives the vault another seller (behind the vault's timelock: another market, another fee limit),
///           this one stops and handOver() passes on what it holds.
contract PactolusRewardSeller {
    uint16 public constant SLIP_BPS = 300;
    uint256 public constant DRIFT_BPS = 1000;
    uint256 public constant DRIP = 3 days;

    IVaultCL public immutable vault;
    PactolusMathV9 public immutable math;
    IRamsesV3Pool public immutable pool;
    address public immutable token;   // what is sold
    address public immutable out;     // what the vault gets
    bool public immutable zeroForOne;
    uint24 public immutable maxSwapFee; // in 1e-6

    uint160 public anchorX96;
    uint64 public anchorAt;
    uint64 public releasedAt;         // proceeds are released up to here
    uint64 public releaseEnd;
    uint256 public locked;            // proceeds still to be released, as of releasedAt
    uint256 private _paying;          // most the pool may ask for right now

    event Sold(uint256 sold, uint256 received, uint256 fee, uint256 unsold, uint160 anchorX96);
    event Released(uint256 amount);
    event HandedOver(address indexed to, uint256 rewards, uint256 proceeds);

    error NotKeeper();
    error NotReplaced();
    error BadConfig();
    error BadCallback();
    error TransferFailed();

    /// @param seedSqrtPriceX96 fair price of the sale pool, from outside it; the pool must be within 5% of it and keep
    ///        enough price history (increaseObservationCardinalityNext, open to anyone, then a swap that moves the price)
    /// @param _maxSwapFee at most 5%
    constructor(IVaultCL _vault, IRamsesV3Factory factory, IRamsesV3Pool _pool, address _token, uint160 seedSqrtPriceX96, uint24 _maxSwapFee) {
        (address a, address b) = (_pool.token0(), _pool.token1());
        address o = _token == a ? b : a;
        (address v0, address v1) = (_vault.token0(), _vault.token1());
        if ((_token != a && _token != b) || (o != v0 && o != v1) || _token == v0 || _token == v1
            || factory.getPool(a, b, _pool.tickSpacing()) != address(_pool) || !PoolAverage.historyOk(_pool)
            || _maxSwapFee == 0 || _maxSwapFee > 50_000) revert BadConfig();
        (uint160 sp,,,,,,) = _pool.slot0();
        math = _vault.math();
        if (!_vault.math().within(seedSqrtPriceX96, sp, 500)) revert BadConfig();
        (vault, pool, token, out, zeroForOne) = (_vault, _pool, _token, o, _token == a);
        maxSwapFee = _maxSwapFee;
        (anchorX96, anchorAt, releasedAt) = (seedSqrtPriceX96, uint64(block.timestamp), uint64(block.timestamp));
    }

    /// @notice Sell what is here, down to the minimum price. Selling nothing is not an error: the anchor still moves.
    function sell() external returns (uint256 sold, uint256 received) {
        if (msg.sender != vault.keeper()) revert NotKeeper();
        release();
        (uint160 sp,,,,,,) = pool.slot0();
        try this.average() returns (uint160 avg) {
            anchorX96 = math.leak(anchorX96, avg, block.timestamp - anchorAt, DRIFT_BPS); // at most one day counts
            anchorAt = uint64(block.timestamp);
        } catch {} // no average: the anchor stays
        uint160 limit = math.swapLimit(anchorX96, anchorX96, anchorX96, SLIP_BPS, zeroForOne);
        uint256 bal = IERC20(token).balanceOf(address(this));
        uint256 fee;
        uint256 extra = IERC20(out).balanceOf(address(this)); // handed over by the seller before this one
        extra = extra > locked ? extra - locked : 0;
        // small gifts stay aside: they must not start the three days again
        if (extra * 20 > locked) (locked, releaseEnd) = (locked + extra, uint64(block.timestamp + DRIP));
        if (bal > 0 && pool.fee() <= maxSwapFee && (zeroForOne ? sp > limit : sp < limit)) {
            uint256 before = IERC20(out).balanceOf(address(this));
            _paying = bal;
            pool.swap(address(this), zeroForOne, int256(bal), limit, "");
            _paying = 0;
            received = IERC20(out).balanceOf(address(this)) - before;
            sold = bal - IERC20(token).balanceOf(address(this));
            fee = received * vault.performanceFeeBps() / 10_000;
            locked += received - fee;
            releaseEnd = uint64(block.timestamp + DRIP);
            if (fee > 0) _send(out, vault.feeRecipient(), fee);
        }
        emit Sold(sold, received, fee, bal - sold, anchorX96);
    }

    /// @notice the sale pool's average price over the last 30 minutes
    function average() external view returns (uint160) { return PoolAverage.sqrtPrice(pool); }

    /// @notice Send the vault what has been released since the last time. Anyone may call it. Pays only while the vault
    ///         knows this seller, because only then a deposit makes the vault collect first.
    function release() public returns (uint256 amount) {
        if (vault.rewardSeller() != address(this)) return 0;
        amount = releasable();
        releasedAt = uint64(block.timestamp);
        if (amount == 0) return 0;
        locked -= amount;
        _send(out, address(vault), amount);
        emit Released(amount);
    }

    /// @notice After the vault got another seller: pass on the reward tokens, and the proceeds not released yet if the
    ///         new one pays out in the same token. Anyone may call it. What does not fit waits here.
    function handOver() external {
        IRewardSellerCL to = IRewardSellerCL(vault.rewardSeller());
        if (address(to) == address(this) || address(to).code.length == 0) revert NotReplaced();
        uint256 r; uint256 p;
        if (to.vault() == address(vault) && to.token() == token) r = IERC20(token).balanceOf(address(this));
        if (to.vault() == address(vault) && to.out() == out) p = IERC20(out).balanceOf(address(this));
        if (p > 0) {
            (locked, releasedAt, releaseEnd) = (0, uint64(block.timestamp), 0);
            _send(out, address(to), p);
        }
        if (r > 0) _send(token, address(to), r);
        emit HandedOver(address(to), r, p);
    }

    function releasable() public view returns (uint256) {
        if (block.timestamp >= releaseEnd) return locked;
        return locked * (block.timestamp - releasedAt) / (releaseEnd - releasedAt);
    }

    function uniswapV3SwapCallback(int256 delta0, int256 delta1, bytes calldata) external {
        uint256 amount = uint256(zeroForOne ? delta0 : delta1);
        if (msg.sender != address(pool) || amount > _paying) revert BadCallback();
        _paying = 0;
        _send(token, msg.sender, amount);
    }

    function _send(address t, address to, uint256 v) internal {
        (bool ok, bytes memory r) = t.call(abi.encodeCall(IERC20.transfer, (to, v)));
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }
}
