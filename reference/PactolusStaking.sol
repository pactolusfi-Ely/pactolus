// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "../src/interfaces/IUniswapV3.sol";
import {PactolusBase} from "../src/PactolusBase.sol";

/// @title PactolusStaking
/// @notice Stake PCTLS, earn the vault performance fees in native HYPE and USDC, in proportion to your share of
///         all staked PCTLS. No tiers, no discounts: 1% of the stake earns 1% of the rewards, every second.
///
///         FULLY IMMUTABLE: no owner, no admin, no keeper, no pause, no upgrade, no rescue. The reward tokens
///         (native HYPE + USDC) are fixed at construction. Every function is
///         open to everyone; the only way PCTLS or rewards leave is to the staker they belong to.
///
///         - Rewards are STREAMED: every amount is paid out linearly over 7 days to whoever is staked during each
///           second (Synthetix-style reward rate per token). Staking right before rewards arrive and leaving right
///           after earns (time staked / 7 days) of that amount, i.e. nothing.
///         - Anyone can add rewards (notifyReward). They first wait in a queue; the queue joins the stream (what is
///           left + queue, over a fresh 7 days) as soon as that does NOT lower the running rate, or when the
///           running stream has ended. So nobody needs to be trusted to notify, and tiny notifies cannot slow the
///           stream down. Every stake / unstake / claim / notify (or roll()) moves the queue in when allowed.
///         - No unstake cooldown: with streaming there is nothing to snipe, so a lock would only add exit risk for
///           stakers. unstake() moves PCTLS only; it never touches a reward token, so no reward can block it.
///         - While nobody is staked the stream is paused (its end moves out), so no rewards are lost.
///         - PCTLS itself pays its holders native HYPE (buy tax). The staked PCTLS sits here, so this contract earns
///           that HYPE for the stakers: harvest() (anyone) claims it from PCTLS and it joins the HYPE reward stream,
///           like any other reward. HYPE pushed here by PCTLS is queued the same way.
///         - Tokens other than PCTLS / USDC sent here by mistake are lost (there is no rescue by design). Plain
///           HYPE sends from anyone but PCTLS are refused.
interface IPctlsRewards {
    function claimRewards(address holder) external;
}

contract PactolusStaking is PactolusBase {
    IERC20 public immutable pctls;
    address public immutable usdc;

    uint32 public constant REWARDS_DURATION = 7 days;
    uint256 private constant PRECISION = 1e18;

    struct Reward {
        uint64 periodFinish;
        uint64 lastUpdate;
        uint256 rateX18;        // reward per second, scaled by 1e18
        uint256 perTokenX36;    // cumulative reward per staked PCTLS wei, scaled by 1e36
        uint256 queued;         // received, not yet in the stream
    }

    mapping(address => Reward) public rewards;                                  // token (address(0) = native HYPE)
    mapping(address => mapping(address => uint256)) public userPerTokenPaidX36; // token => user
    mapping(address => mapping(address => uint256)) public accrued;             // token => user

    mapping(address => uint256) public balanceOf; // staked PCTLS
    uint256 public totalStaked;
    uint256 public nativeBooked; // HYPE held for rewards (queued, streaming or earned, not yet paid)

    event Staked(address indexed user, uint256 amount);
    event Unstaked(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, address indexed token, uint256 amount);
    event RewardQueued(address indexed token, address indexed from, uint256 amount);
    event StreamStarted(address indexed token, uint256 amount, uint256 rateX18, uint64 periodFinish);

    error ZeroAmount();
    error Insufficient();
    error NotRewardToken();
    error BadValue();

    constructor(address _pctls, address _usdc) {
        if (_pctls.code.length == 0 || _usdc.code.length == 0 || _pctls == _usdc) revert BadConfig();
        (pctls, usdc) = (IERC20(_pctls), _usdc);
    }

    /// @notice PCTLS holder rewards (native HYPE) arrive here (cheap: PCTLS may send with a small gas stipend);
    ///         harvest() books them into the stakers' HYPE stream.
    receive() external payable {
        if (msg.sender != address(pctls)) revert BadValue();
    }

    /// @notice Claim the HYPE that the staked PCTLS earned as a PCTLS holder, and stream it to the stakers
    ///         (also books HYPE that PCTLS pushed here earlier).
    function harvest() external nonReentrant {
        try IPctlsRewards(address(pctls)).claimRewards(address(this)) {} catch {}
        uint256 extra = address(this).balance - nativeBooked;
        if (extra > 0) {
            nativeBooked += extra;
            rewards[address(0)].queued += extra;
            emit RewardQueued(address(0), address(pctls), extra);
        }
        _roll(address(0));
    }

    // ------------------------------------------------------------------ views
    /// @notice `user`'s share of all staked PCTLS, in bps: the share of every reward they earn.
    function shareBps(address user) external view returns (uint256) {
        uint256 t = totalStaked;
        return t == 0 ? 0 : balanceOf[user] * 10_000 / t;
    }

    function isRewardToken(address token) public view returns (bool) { return token == address(0) || token == usdc; }

    function rewardPerTokenX36(address token) public view returns (uint256 x) {
        Reward storage r = rewards[token];
        x = r.perTokenX36;
        uint256 supply = totalStaked;
        if (supply > 0) {
            uint256 t = block.timestamp < r.periodFinish ? block.timestamp : r.periodFinish;
            if (t > r.lastUpdate) x += (t - r.lastUpdate) * r.rateX18 * PRECISION / supply;
        }
    }

    function earned(address user, address token) public view returns (uint256) {
        return accrued[token][user]
            + balanceOf[user] * (rewardPerTokenX36(token) - userPerTokenPaidX36[token][user]) / (PRECISION * PRECISION);
    }

    // ------------------------------------------------------------------ user actions
    /// @notice Stake `amount` PCTLS for msg.sender (approve first). It earns rewards from now on.
    function stake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _updateAll(msg.sender);
        uint256 before = pctls.balanceOf(address(this));
        _pull(address(pctls), amount);
        amount = pctls.balanceOf(address(this)) - before;
        if (amount == 0) revert ZeroAmount();
        balanceOf[msg.sender] += amount;
        totalStaked += amount;
        emit Staked(msg.sender, amount);
    }

    /// @notice Take PCTLS back, any time; rewards stay claimable.
    function unstake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _updateAll(msg.sender);
        if (amount > balanceOf[msg.sender]) revert Insufficient();
        balanceOf[msg.sender] -= amount;
        totalStaked -= amount;
        _send(address(pctls), msg.sender, amount);
        emit Unstaked(msg.sender, amount);
    }

    /// @notice Claim both reward tokens.
    function claim() external nonReentrant {
        _updateAll(msg.sender);
        _pay(address(0));
        _pay(usdc);
    }

    /// @notice Claim one reward token (if the other cannot be transferred to you for any reason).
    function claimToken(address token) external nonReentrant {
        if (!isRewardToken(token)) revert NotRewardToken();
        _updateAll(msg.sender);
        _pay(token);
    }

    // ------------------------------------------------------------------ rewards in (anyone)
    /// @notice Add `amount` of a reward token (native HYPE: token = address(0), send it as msg.value; USDC: approve
    ///         first). It is queued and joins the 7-day stream as soon as that does not slow the stream down.
    function notifyReward(address token, uint256 amount) external payable nonReentrant {
        if (!isRewardToken(token)) revert NotRewardToken();
        if (token == address(0)) {
            if (msg.value != amount) revert BadValue();
            nativeBooked += amount;
        } else {
            if (msg.value != 0) revert BadValue();
            uint256 before = IERC20(token).balanceOf(address(this));
            _pull(token, amount);
            amount = IERC20(token).balanceOf(address(this)) - before;
        }
        if (amount == 0) revert ZeroAmount();
        Reward storage r = rewards[token];
        r.queued += amount;
        emit RewardQueued(token, msg.sender, amount);
        _updatePool(r);
        _startStream(token, r);
    }

    /// @notice Move queued rewards into the stream if allowed now (every user action does this too).
    function roll() external nonReentrant {
        _roll(address(0));
        _roll(usdc);
    }

    // ------------------------------------------------------------------ internals
    function _roll(address token) internal {
        Reward storage r = rewards[token];
        _updatePool(r);
        _startStream(token, r);
    }

    /// @dev bring one stream up to now. With nobody staked no stream time is used: the end moves out instead.
    function _updatePool(Reward storage r) internal {
        uint256 supply = totalStaked;
        if (supply == 0) {
            if (r.periodFinish > r.lastUpdate) r.periodFinish = uint64(block.timestamp + (r.periodFinish - r.lastUpdate));
            r.lastUpdate = uint64(block.timestamp);
            return;
        }
        uint256 t = block.timestamp < r.periodFinish ? block.timestamp : r.periodFinish;
        if (t > r.lastUpdate) {
            r.perTokenX36 += (t - r.lastUpdate) * r.rateX18 * PRECISION / supply;
            r.lastUpdate = uint64(t);
        }
    }

    /// @dev queue -> stream: (what is left + queue) over a fresh 7 days, but only if the running stream has ended
    ///      or the new rate is not lower than the running one. Call after _updatePool.
    function _startStream(address token, Reward storage r) internal {
        uint256 q = r.queued;
        if (q == 0) return;
        uint256 leftoverX18 = r.periodFinish > r.lastUpdate ? (r.periodFinish - r.lastUpdate) * r.rateX18 : 0;
        uint256 rate = (q * PRECISION + leftoverX18) / REWARDS_DURATION;
        if (leftoverX18 > 0 && rate < r.rateX18) return;
        r.queued = 0;
        r.rateX18 = rate;
        r.lastUpdate = uint64(block.timestamp);
        r.periodFinish = uint64(block.timestamp + REWARDS_DURATION);
        emit StreamStarted(token, q, rate, r.periodFinish);
    }

    /// @dev must run before the user's balance or totalStaked changes
    function _updateAll(address user) internal {
        uint256 bal = balanceOf[user];
        _updateOne(address(0), user, bal);
        _updateOne(usdc, user, bal);
    }

    function _updateOne(address token, address user, uint256 bal) internal {
        Reward storage r = rewards[token];
        _updatePool(r);
        uint256 x = r.perTokenX36;
        accrued[token][user] += bal * (x - userPerTokenPaidX36[token][user]) / (PRECISION * PRECISION);
        userPerTokenPaidX36[token][user] = x;
        _startStream(token, r);
    }

    function _pay(address token) internal {
        uint256 a = accrued[token][msg.sender];
        if (a == 0) return;
        accrued[token][msg.sender] = 0;
        if (token == address(0)) nativeBooked -= a;
        _send(token, msg.sender, a);
        emit RewardPaid(msg.sender, token, a);
    }
}
