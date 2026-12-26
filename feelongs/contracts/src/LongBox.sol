// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IRegistry {
    function setLink(uint256 link) external;
    function linkOf(address emitter) external view returns (uint256);
    function callbackCollector() external view returns (address);
    function callbackCostOf(bytes calldata payload, uint64 gasLimit, uint64 gasPrice) external view returns (uint256);
    function minCallbackGasPrice() external view returns (uint256);
}

interface ILane {
    struct Options {
        uint8 confirmations;
        address callbackTo;
        uint64 callbackGasLimit;
        uint64 callbackGasPrice;
        uint64 callbackPriorityFee;
        uint256 maxVerdictFee;
        uint256 maxFillFee;
        bool blocking;
        uint8 maxFills;
        uint64 fillGasLimit;
        uint64 minFillNotional;
        uint8 addFills;
    }

    function emitIntent(bytes calldata payload) external returns (bytes32);
    function emitIntentWithOptions(bytes calldata payload, Options calldata options) external payable returns (bytes32);
}

interface ICore {
    function requireLive(uint64 maxAgeMs) external view returns (uint64 height, uint64 timeMs);
}

/// One user's box for a fee-funded long. TESTNET, PLAY MONEY, NOT AUDITED.
///
/// It asks Elysium's EL1Write to trade on one HyperCore account and one perp. It never holds the user's dollars and has no function
/// that moves any. There is one box per user, because a registry link belongs to the contract that calls: a shared contract would
/// trade everybody's fees on one account, with one liquidation price for all.
///
/// The bot can only buy, within the limits below. The owner alone picks the leverage, pauses, closes and changes the bot.
/// A transaction that went through does NOT mean that HyperCore took the order. Look at the order (by its cloid) and the position.
contract LongBox {
    uint256 public constant CHAIN = 99801; // Elysium testnet, and nothing else
    ILane internal constant LANE = ILane(address(0x3333));
    IRegistry internal constant REGISTRY = IRegistry(address(0x3335));
    ICore internal constant CORE = ICore(address(0xE15));
    /// Where EL1Write's answers come from on the testnet. ANYBODY can send a false answer through it, so this only keeps noise out.
    address public constant DISPATCHER = 0xBE24C17BD7737129602484D028338d8CA3D6dc64;
    address internal constant MARK = address(0x806);
    address internal constant ORACLE = address(0x807);
    address internal constant POSITION = address(0x813);

    uint32 public constant MAX_LEVERAGE = 5;
    uint64 public constant MAX_AGE_MS = 5_000; // HyperCore data older than this is not used
    uint64 public constant MAX_WAIT_MS = 30_000; // the longest an order may be on its way
    uint256 public constant MIN_ORDER = 10e6; // dollars with 6 decimals
    uint256 public constant MAX_ABOVE_BPS = 100; // a buy pays at most 1% over the mark price
    uint256 public constant MAX_GAP_BPS = 200; // and only while mark and oracle are within 2%
    uint64 internal constant ANSWER_GAS = 100_000;

    address public immutable owner;
    address public immutable account; // the HyperCore account it trades on
    uint32 public immutable asset; // the perp's index on HyperCore. A wrong one, or wrong decimals, cannot be corrected later
    uint256 public immutable toE8; // from HyperCore's raw price to 8 decimals

    address public bot;
    uint32 public leverage = 1;
    bool public paused;
    /// Dollars of orders the bot may still send, 6 decimals. An order counts in full at its worst price, also if it is not filled.
    uint256 public allowance;
    /// How many buys were sent. The next one must name this number, so the same buy cannot go out twice.
    uint64 public buys;
    uint64 public lastDeadline;

    struct Close {
        uint64 size;
        uint64 sentAt;
        uint64 deadline;
    }

    Close[] internal _closes;
    /// The questions sent by `ask`. An answer to anything else is refused.
    mapping(bytes32 intent => bool) public asked;

    event Bought(uint64 indexed number, uint128 cloid, uint64 size, uint64 limitPrice, uint64 deadline, bytes32 intent);
    event Closing(
        uint64 indexed number, uint128 cloid, uint64 size, uint64 limitPrice, uint64 deadline, bytes32 intent
    );
    event LeverageSent(uint32 leverage, bytes32 intent);
    event Asked(bytes32 intent);
    /// Anyone can make this event for a question that was asked. Only the signature says something, and only about who signed.
    event Answer(bytes32 indexed intent, uint8 status, uint64 height, uint128 filled, bytes signature);
    event Paused(bool paused);
    event BotSet(address bot);
    event AllowanceSet(uint256 dollars);

    error WrongChain();
    error NotOwner();
    error NotBot();
    error IsPaused();
    error Refused(string why);

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(address owner_, address account_, address bot_, uint32 asset_, uint8 szDecimals, uint256 allowance_) {
        if (block.chainid != CHAIN) revert WrongChain();
        if (owner_ == address(0) || account_ == address(0)) revert Refused("zero address");
        if (szDecimals > 6) revert Refused("size decimals");
        (owner, account, asset) = (owner_, account_, asset_);
        toE8 = 10 ** (2 + szDecimals);
        _setBot(bot_);
        allowance = allowance_;
        emit AllowanceSet(allowance_);
        REGISTRY.setLink(uint256(uint160(account_)));
    }

    // ---- The bot ----

    /// Buys `size` at `limitPrice` or better, at once or not at all. Size and price have 8 decimals.
    /// Its reads must be declared in the transaction's access list.
    function buy(uint64 number, uint64 size, uint64 limitPrice, uint64 deadline) external returns (bytes32 intent) {
        if (msg.sender != bot) revert NotBot();
        if (paused) revert IsPaused();
        if (number != buys) revert Refused("not the next buy");
        uint64 time = _quiet();
        if (deadline <= time || deadline > time + MAX_WAIT_MS) revert Refused("deadline");

        uint256 mark = _price(MARK);
        uint256 oracle = _price(ORACLE);
        if ((mark > oracle ? mark - oracle : oracle - mark) * 10_000 > oracle * MAX_GAP_BPS) {
            revert Refused("mark and oracle too far apart");
        }
        if (uint256(limitPrice) * 10_000 > mark * (10_000 + MAX_ABOVE_BPS)) revert Refused("price too high");
        uint256 dollars = (uint256(size) * limitPrice + 1e10 - 1) / 1e10;
        if (uint256(size) * limitPrice < MIN_ORDER * 1e10) revert Refused("under $10");
        if (dollars > allowance) revert Refused("over the allowance");

        (int64 held, uint32 set, bool isolated) = _position();
        if (held < 0) revert Refused("a short is open");
        if (set != leverage || !isolated) revert Refused("leverage not set on HyperCore");

        allowance -= dollars;
        buys = number + 1;
        lastDeadline = deadline;
        uint128 cloid = buyCloid(number);
        intent = _send(_order(true, size, limitPrice, deadline, cloid));
        emit Bought(number, cloid, size, limitPrice, deadline, intent);
    }

    /// Sends the owner's leverage, isolated, to HyperCore once more. Harmless to repeat.
    function sendLeverage() external returns (bytes32) {
        if (msg.sender != bot && msg.sender != owner) revert NotBot();
        return _sendLeverage();
    }

    // ---- The owner ----

    /// 1 to 5, and only while no long is open and no order is on its way. Reads HyperCore: needs an access list.
    function setLeverage(uint32 leverage_) external onlyOwner returns (bytes32) {
        if (leverage_ == 0 || leverage_ > MAX_LEVERAGE) revert Refused("leverage is 1 to 5");
        _quiet();
        (int64 held,,) = _position();
        if (held != 0) revert Refused("a position is open");
        leverage = leverage_;
        return _sendLeverage();
    }

    /// Sells, reduce-only, and pauses the bot. Works without the bot and without any read, so also from a plain wallet.
    /// `size` may be more than is held: HyperCore only reduces. Look at the position afterwards; what is left needs another close.
    function close(uint64 size, uint64 limitPrice) external onlyOwner returns (bytes32 intent) {
        if (size == 0 || limitPrice == 0) revert Refused("size and price");
        _setPaused(true);
        uint64 sentAt = uint64(block.timestamp) * 1000;
        uint64 deadline = sentAt + 60_000;
        uint64 number = uint64(_closes.length);
        uint128 cloid = closeCloid(number);
        _closes.push(Close(size, sentAt, deadline));
        intent = _send(_order(false, size, limitPrice, deadline, cloid));
        emit Closing(number, cloid, size, limitPrice, deadline, intent);
    }

    function pause() external onlyOwner {
        _setPaused(true);
    }

    function resume() external onlyOwner {
        _setPaused(false);
    }

    function setBot(address bot_) external onlyOwner {
        _setBot(bot_);
    }

    /// Replaces what is left. In dollars of orders, not of fees: $100 of fees at 5x are $500 of orders.
    function setAllowance(uint256 dollars) external onlyOwner {
        allowance = dollars;
        emit AllowanceSet(dollars);
    }

    /// Cancels an order that does not exist and wants a signed answer. Whoever signed it is this box's agent.
    /// The value pays for the answer (see `askCost`); what is left of it stays with EL1Write.
    function ask() external payable onlyOwner returns (bytes32 intent) {
        if (block.chainid != CHAIN) revert WrongChain();
        ILane.Options memory o;
        o.callbackTo = address(this);
        o.callbackGasLimit = ANSWER_GAS;
        o.callbackGasPrice = _askPrice();
        o.maxVerdictFee = askCost();
        if (msg.value < o.maxVerdictFee) revert Refused("send askCost() along");
        intent = LANE.emitIntentWithOptions{value: msg.value}(_cancel(), o);
        asked[intent] = true;
        emit Asked(intent);
    }

    /// EL1Write's answer. Nothing here believes it: the dispatcher passes on whatever anybody gives it. Ask several times and compare
    /// who signed, as `node cli.js agent --elysium` does.
    function onVerdict(bytes32 intent, uint8 status, uint64 height, uint128 filled, bytes calldata signature) external {
        if (msg.sender != DISPATCHER) revert Refused("not the dispatcher");
        if (!asked[intent]) revert Refused("nobody asked this");
        if (signature.length != 65) revert Refused("signature");
        emit Answer(intent, status, height, filled, signature);
    }

    // ---- Views ----

    function buyCloid(uint64 number) public view returns (uint128) {
        return uint128(uint256(keccak256(abi.encode(CHAIN, address(this), "buy", number))));
    }

    function closeCloid(uint64 number) public view returns (uint128) {
        return uint128(uint256(keccak256(abi.encode(CHAIN, address(this), "close", number))));
    }

    function closes() external view returns (uint256) {
        return _closes.length;
    }

    function closeAt(uint64 number) external view returns (uint128 cloid, uint64 size, uint64 sentAt, uint64 deadline) {
        Close memory c = _closes[number];
        return (closeCloid(number), c.size, c.sentAt, c.deadline);
    }

    /// Everything the bot needs to know, in one look.
    function state()
        external
        view
        returns (
            address bot_,
            uint32 leverage_,
            bool paused_,
            uint256 allowance_,
            uint64 buys_,
            uint64 closes_,
            uint64 lastDeadline_
        )
    {
        return (bot, leverage, paused, allowance, buys, uint64(_closes.length), lastDeadline);
    }

    /// The whole long and a price `belowBps` under the mark, rounded to a price HyperCore takes. Put both into `close`.
    function closeQuote(uint256 belowBps) external view returns (uint64 size, uint64 limitPrice) {
        if (belowBps > 1_000) revert Refused("at most 10%");
        CORE.requireLive(MAX_AGE_MS);
        (int64 held,,) = _position();
        if (held <= 0) revert Refused("no long is open");
        uint256 price = (_price(MARK) * (10_000 - belowBps)) / 10_000;
        uint256 step = toE8; // at most 6 - szDecimals decimals
        while (price / step >= 100_000 && step < 1e8) step *= 10; // at most 5 digits that count, whole numbers always
        price = ((price + step - 1) / step) * step;
        return (uint64(uint256(int256(held)) * (1e10 / toE8)), uint64(price));
    }

    function askCost() public view returns (uint256) {
        return (REGISTRY.callbackCostOf(_cancel(), ANSWER_GAS, _askPrice()) * 3 + 1) / 2;
    }

    // ---- Inside ----

    function _askPrice() internal view returns (uint64) {
        return uint64(REGISTRY.minCallbackGasPrice() * 2);
    }

    /// HyperCore's data is fresh, and the last buy is over: filled and in the position by now, or expired.
    function _quiet() internal view returns (uint64 timeMs) {
        (, timeMs) = CORE.requireLive(MAX_AGE_MS);
        if (timeMs <= lastDeadline) revert Refused("the last buy is still on its way");
    }

    function _setBot(address bot_) internal {
        bot = bot_;
        emit BotSet(bot_);
    }

    function _setPaused(bool paused_) internal {
        paused = paused_;
        emit Paused(paused_);
    }

    function _sendLeverage() internal returns (bytes32 intent) {
        intent = _send(abi.encodePacked(hex"01010001", abi.encode(asset, false, leverage)));
        emit LeverageSent(leverage, intent);
    }

    /// The only ways out are here: a leverage, an order for `asset`, and (in `ask`) a cancel. No transfer can be built.
    function _send(bytes memory payload) internal returns (bytes32) {
        if (block.chainid != CHAIN) revert WrongChain();
        return LANE.emitIntent(payload);
    }

    /// A batch of one, because only batches can carry a deadline. A sale is always reduce-only. 3 = IOC.
    function _order(bool isBuy, uint64 size, uint64 limitPrice, uint64 deadline, uint128 cloid)
        internal
        view
        returns (bytes memory)
    {
        return abi.encodePacked(
            hex"01010104",
            abi.encode(uint256(1), deadline),
            abi.encode(asset, isBuy, limitPrice, size, !isBuy, uint8(3), cloid)
        );
    }

    function _cancel() internal view returns (bytes memory) {
        return abi.encodePacked(hex"0100000b", abi.encode(asset, uint128(1)));
    }

    /// EL1Read takes plain arguments without a function name. A bad read can eat all the gas it gets, hence the limit.
    function _read(address what, bytes memory args, uint256 length) internal view returns (bytes memory out) {
        bool ok;
        (ok, out) = what.staticcall{gas: 200_000}(args);
        if (!ok || out.length != length) revert Refused("HyperCore cannot be read");
    }

    function _price(address what) internal view returns (uint256 price) {
        price = abi.decode(_read(what, abi.encode(asset), 32), (uint64)) * toE8;
        if (price == 0) revert Refused("no price");
    }

    function _position() internal view returns (int64 held, uint32 set, bool isolated) {
        (held,,, set, isolated) =
            abi.decode(_read(POSITION, abi.encode(account, asset), 160), (int64, uint64, int64, uint32, bool));
    }
}
