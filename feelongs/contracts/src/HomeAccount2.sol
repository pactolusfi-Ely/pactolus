// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FeeRoad, IERC20} from "./FeeRoad.sol";
import {FeeBox, IVault, ISecondPrice} from "./FeeBox.sol";

import {ICoreWriter, IDepositVault, IHyperRouter} from "./HomeAccount.sol";

/// @title HomeAccount2: a Hyperliquid account that can only send its PROFIT home, into its owner's vault shares, from longs and shorts.
///        TESTNET, NOT AUDITED.
/// @notice What is new: `profit` understands an open short, and `closeShort` buys one back. All else is HomeAccount, word for word.
///         One per owner, at the same address on both chains (CREATE2 through the usual deployer, salt 0).
///         - On HyperEVM it IS the Hyperliquid account of the positions: HyperCore obeys this contract, through CoreWriter.
///         - On Elysium it receives what it sent itself and puts it into the vault, as shares of the owner's FeeBox.
///
///         WHY A CONTRACT. An agent key can trade and never withdraw, so from an ordinary account the way home takes the owner's own
///         signature every time. Here the withdrawal is a fixed function instead of a key.
///
///         THE BOT may say "now", three times on the way: `pull` (Hyperliquid to here), `send` (here to this address on Elysium) and
///         `invest` (into the vault). It never names a receiver. Only for the vault it may name a smaller amount and do it in parts.
///
///         WHAT IS PROFIT is worked out here, from HyperCore's own numbers: all that is in the account, with open positions counted at
///         what they were opened for, minus every dollar of fees the owner's FeeRoad brought (and what the owner says they put in
///         themself: `kept`).
///         So fees, earlier losses, trading fees and funding come first, and a gain that is only on paper does not count.
///         A gift to the account counts as profit: it goes to the owner's shares.
///
///         THE OWNER, an ordinary wallet, can take everything out at any time, on all three places, without bot, vault or bridge:
///         `core` moves money inside or out of Hyperliquid, `close` and `closeShort` end a position there, `exit` takes tokens here.
///         Nothing can be upgraded.
contract HomeAccount2 {
    uint256 public constant version = 2;
    uint256 internal constant ELYSIUM = 99801;
    uint256 internal constant HYPER_EVM = 998;
    address internal constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint256 internal constant Q96 = 2 ** 96;

    IERC20 internal constant ELYSIUM_USDC = IERC20(0x7D29d8047B905000459c0E80c34a26CeedcB47b2);
    IERC20 internal constant USDC = IERC20(0x2B3370eE501B4a559b57D449569354196457D8Ab);
    IHyperRouter internal constant ROUTER = IHyperRouter(0x1aAE2caD8B0249905492087EF230FcCEa3707C45); // on HyperEVM
    address internal constant GATEWAY = 0x792487eF5E423104bec94e8c58E814e5E0450cEA;
    ICoreWriter internal constant CORE = ICoreWriter(0x3333333333333333333333333333333333333333);
    address internal constant USDC_SYSTEM = 0x2000000000000000000000000000000000000000;
    address internal constant POSITION = address(0x813);
    address internal constant FREE = address(0x803);
    address internal constant SUMMARY = address(0x80F);
    uint32 internal constant PERPS = 0;
    uint32 internal constant SPOT = type(uint32).max;

    uint256 public constant LOST_AFTER = 1 hours; // a withdrawal that has not come by then never will
    uint256 public constant MIN_TICKET_GAS = 300_000; // for the bridge's last step on Elysium; less could leave the money waiting there
    uint256 public constant MIN_TICKET_PRICE = 0.2 gwei;
    uint256 public constant MAX_AGE = 15 minutes; // of the vault's price
    uint256 public constant NEAR_BPS = 100; // the pool to the vault's price
    uint256 public constant MAX_COST_BPS = 150; // the shares may be worth this much less than the money, not more

    address public immutable owner;
    /// @notice The road that brings the fees to this account.
    address public immutable road;
    /// @notice The perps this account may have positions in. With a position in any other one nothing goes home.
    uint32[] public assets;

    /// @notice May call `pull`, `send` and `invest`, and nothing else. address(0): switched off.
    address public bot;
    /// @notice On this chain nothing goes home while true.
    bool public stopped;
    /// @notice Smallest amount `pull` sends home.
    uint256 public least = 1e6;
    /// @notice Dollars the owner put into the account themself. They are no profit.
    uint256 public kept;
    /// @notice Asked from Hyperliquid, and sent on from here, in all.
    uint256 public pulled;
    uint256 public sent;
    uint64 public pulledAt;
    /// @notice On Elysium: where the shares go, and the dollars that became shares so far.
    FeeBox public feeBox;
    uint256 public invested;
    uint256 private _lock = 1;

    event Pulled(uint256 amount);
    event Sent(uint256 amount, uint256 ticket);
    event Invested(uint256 amount, uint256 shares);
    event Exited(address indexed token, address indexed to, uint256 amount);
    event Set(string what, uint256 value);

    error WrongChain();
    error BadOwner();
    error NotOwner();
    error NotBot();
    error Busy();
    error IsStopped();
    error NoRoad();
    error OnItsWay();
    error NoProfit();
    error OtherPosition();
    error CannotRead();
    error Ticket();
    error NotMoved();
    error BadFeeBox();
    error OldPrice();
    error PriceMoved();
    error Slippage();
    error BadReceiver();
    error NotPaid();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyBot() {
        if ((msg.sender != bot || bot == address(0)) && msg.sender != owner) revert NotBot();
        if (stopped) revert IsStopped();
        _;
    }

    modifier on(uint256 chain) {
        if (block.chainid != chain) revert WrongChain();
        _;
    }

    modifier once() {
        if (_lock != 1) revert Busy();
        _lock = 2;
        _;
        _lock = 1;
    }

    /// @dev The same arguments on both chains, or it is another address.
    constructor(address owner_, address bot_, uint32[] memory assets_) {
        if (block.chainid != ELYSIUM && block.chainid != HYPER_EVM) revert WrongChain();
        if (owner_ == address(0) || owner_ == bot_ || _isContract(owner_)) revert BadOwner();
        (owner, bot, assets) = (owner_, bot_, assets_);
        bytes32 code = keccak256(abi.encodePacked(type(FeeRoad).creationCode, abi.encode(owner_, address(this))));
        road = address(uint160(uint256(keccak256(abi.encodePacked(hex"ff", DEPLOYER, bytes32(0), code)))));
    }

    receive() external payable {}

    // ---- the way home: the bot, on HyperEVM ----

    /// @notice Realised profit that could go home now, before what is needed as margin. Below zero: that much is missing first.
    function profit() public view on(HYPER_EVM) returns (int256 amount) {
        if (road.code.length == 0) revert NoRoad();
        (int64 value,,, int64 cash) = abi.decode(_read(SUMMARY, abi.encode(PERPS, address(this)), 128), (int64, uint64, uint64, int64));
        int256 worth = cash;
        amount = cash;
        for (uint256 i; i < assets.length; i++) {
            (int64 held, uint64 cost,,,) =
                abi.decode(_read(POSITION, abi.encode(address(this), assets[i]), 160), (int64, uint64, int64, uint32, bool));
            uint256 mark = abi.decode(_read(address(0x806), abi.encode(assets[i]), 32), (uint64));
            worth += int256(held) * int256(mark);
            // cash is low by what a long cost, and high by what a short was sold for
            amount += held < 0 ? -int256(uint256(cost)) : int256(uint256(cost));
        }
        // Another position than these would make the sum wrong. A cent and 0.1% for rounding.
        int256 off = worth > value ? worth - value : value - worth;
        if (off > 10_000 + (worth > 0 ? worth : -worth) / 1000) revert OtherPosition();
        amount -= int256(FeeRoad(road).moved() + kept);
    }

    /// @notice Asks HyperCore for the realised profit. It comes to this contract a moment later; a refusal is not reported.
    function pull() external on(HYPER_EVM) onlyBot returns (uint256 amount) {
        uint256 come = sent + USDC.balanceOf(address(this));
        if (come < pulled) {
            // until it has come, HyperCore's numbers may still contain it, and it would be asked for twice
            if (block.timestamp < uint256(pulledAt) + LOST_AFTER) revert OnItsWay();
            pulled = come;
        }
        if (block.timestamp < uint256(pulledAt) + 10) revert OnItsWay();
        int256 all = profit();
        uint256 free = abi.decode(_read(FREE, abi.encode(address(this)), 32), (uint64));
        if (all <= 0) revert NoProfit();
        amount = uint256(all) < free ? uint256(all) : free;
        if (amount < least || amount == 0) revert NoProfit();
        pulled += amount;
        pulledAt = uint64(block.timestamp);
        _core(13, abi.encode(USDC_SYSTEM, address(0), PERPS, SPOT, uint64(0), uint64(amount * 100)));
        emit Pulled(amount);
    }

    /// @notice All USDC here goes to this same address on Elysium. The caller pays the ticket and gets back what is left of it.
    function send(uint256 maxGas, uint256 gasPriceBid) external payable on(HYPER_EVM) onlyBot once returns (uint256 amount) {
        if (maxGas < MIN_TICKET_GAS || gasPriceBid < MIN_TICKET_PRICE || msg.value <= maxGas * gasPriceBid) revert Ticket();
        amount = USDC.balanceOf(address(this));
        if (amount == 0) revert NoProfit();
        sent += amount;
        USDC.approve(GATEWAY, amount);
        bytes memory out = ROUTER.outboundTransferCustomRefund{value: msg.value}(
            address(USDC), msg.sender, address(this), amount, maxGas, gasPriceBid,
            abi.encode(msg.value - maxGas * gasPriceBid, "")
        );
        if (USDC.balanceOf(address(this)) != 0) revert NotMoved();
        emit Sent(amount, abi.decode(out, (uint256)));
    }

    // ---- the bot, on Elysium ----

    /// @notice USDC here becomes vault shares in the owner's FeeBox. The vault's price must be fresh, the pool near it, the second
    ///         price key must agree, and the shares must be worth the money but for 1.5%.
    /// @param most how much at most. A V9 vault takes USDC alone only up to 20% of its size a day, so more than that has to go in parts.
    /// @param minShares can only make the checks stricter
    function invest(uint256 most, uint256 minShares) external on(ELYSIUM) onlyBot once returns (uint256 shares) {
        FeeBox box = feeBox;
        if (address(box) == address(0)) revert BadFeeBox();
        IVault v = box.vault();
        uint256 held = ELYSIUM_USDC.balanceOf(address(this));
        uint256 amount = held < most ? held : most;
        if (amount == 0) revert NoProfit();
        uint160 ref = v.refSqrtPriceX96();
        if (block.timestamp > uint256(v.refUpdatedAt()) + MAX_AGE) revert OldPrice();
        (uint160 now_,) = v.sqrtPrice();
        (uint256 a, uint256 b) = (uint256(now_) * now_ / Q96, uint256(ref) * ref / Q96);
        if ((a > b ? a - b : b - a) * 10_000 > b * NEAR_BPS) revert PriceMoved();
        ISecondPrice(v.oracle()).checkFor(address(v), now_);

        uint256 before = v.balanceOf(address(box));
        ELYSIUM_USDC.approve(address(v), amount);
        IDepositVault(address(v)).deposit(0, amount, minShares, address(box));
        ELYSIUM_USDC.approve(address(v), 0);
        amount = held - ELYSIUM_USDC.balanceOf(address(this));
        shares = v.balanceOf(address(box)) - before;
        (uint256 all0, uint256 all1) = v.getTotalAmounts();
        uint256 value = (all0 * b / Q96 + all1) * shares / v.totalSupply();
        if (amount == 0 || value * 10_000 < amount * (10_000 - MAX_COST_BPS)) revert Slippage();
        invested += amount;
        emit Invested(amount, shares);
    }

    // ---- the owner ----

    /// @notice Allows the agent of a LongBox or a ShortBox to trade for this account. It can never withdraw. Look the address up first: `cli.js agent`.
    function approveAgent(address agent, string calldata name) external onlyOwner on(HYPER_EVM) {
        _core(9, abi.encode(agent, name));
    }

    /// @notice Takes money out of the Hyperliquid account, or moves it inside. Any token, any receiver: it is the owner's.
    /// @param from,into 0 = perps, 0xffffffff = spot. `amount` in the token's own steps on HyperCore, for USDC 8 decimals.
    function core(address to, uint32 from, uint32 into, uint64 token, uint64 amount) external onlyOwner on(HYPER_EVM) {
        if (to == address(0)) revert BadReceiver();
        _core(13, abi.encode(to, address(0), from, into, token, amount));
    }

    /// @notice Ends a long: sells on Hyperliquid, reduce-only, at once or not at all, without LongBox or Elysium. Size and price with 8 decimals.
    function close(uint32 asset, uint64 size, uint64 limitPrice) external onlyOwner on(HYPER_EVM) {
        _core(1, abi.encode(asset, false, limitPrice, size, true, uint8(3), uint128(0)));
    }

    /// @notice Ends a short: the same as a purchase. Reduce-only, so with the wrong one of the two nothing happens.
    function closeShort(uint32 asset, uint64 size, uint64 limitPrice) external onlyOwner on(HYPER_EVM) {
        _core(1, abi.encode(asset, true, limitPrice, size, true, uint8(3), uint128(0)));
    }

    /// @notice All this contract holds of one token on this chain; address(0) is HYPE. Asks no vault, bridge or Hyperliquid.
    function exit(address token, address to) external onlyOwner once returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert BadReceiver();
        amount = token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
        if (amount == 0) revert NotPaid();
        if (block.chainid == HYPER_EVM && token == address(USDC)) sent += amount;
        bool ok;
        bytes memory out;
        if (token == address(0)) {
            (ok,) = to.call{value: amount}("");
        } else {
            (ok, out) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
            ok = ok && (out.length == 0 || (out.length >= 32 && abi.decode(out, (uint256)) == 1));
        }
        if (!ok) revert NotPaid();
        emit Exited(token, to, amount);
    }

    /// @notice Where the shares go. It must be the owner's own box, for a vault with USDC.
    function setFeeBox(FeeBox box) external onlyOwner on(ELYSIUM) {
        if (address(box) != address(0) && (box.owner() != owner || box.usdc() != address(ELYSIUM_USDC))) revert BadFeeBox();
        feeBox = box;
        emit Set("feeBox", uint160(address(box)));
    }

    function setBot(address bot_) external onlyOwner {
        if (bot_ == owner) revert BadOwner();
        bot = bot_;
        emit Set("bot", uint160(bot_));
    }

    function setKept(uint256 dollars) external onlyOwner {
        kept = dollars;
        emit Set("kept", dollars);
    }

    function setLeast(uint256 dollars) external onlyOwner {
        least = dollars;
        emit Set("least", dollars);
    }

    function stop(bool yes) external onlyOwner {
        stopped = yes;
        emit Set("stopped", yes ? 1 : 0);
    }

    // ---- inside ----

    function _core(uint24 action, bytes memory data) internal {
        CORE.sendRawAction(abi.encodePacked(uint8(1), action, data));
    }

    function _read(address what, bytes memory args, uint256 length) internal view returns (bytes memory out) {
        bool ok;
        (ok, out) = what.staticcall{gas: 200_000}(args);
        if (!ok || out.length != length) revert CannotRead();
    }

    /// @dev a wallet that only borrows code (EIP-7702) still has its key and counts as a wallet
    function _isContract(address who) internal view returns (bool) {
        bytes memory code = who.code;
        return code.length != 0 && !(code.length == 23 && code[0] == 0xef && code[1] == 0x01 && code[2] == 0x00);
    }
}
