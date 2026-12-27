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
/// The bot can buy within the limits below. It can sell only what one of three rules allows, all off until the owner sets them, and all
/// judged here from HyperCore's own numbers:
///   - take profit: never below the owner's target, so never at a loss;
///   - safety brake: only while the long is closer to liquidation than the owner wants. This one may sell at a loss, that is its purpose;
///   - trend: only while the price is under this box's own slow average by the owner's band. This one may sell at a loss too.
/// Two rules can hold buying back, also off at first: part of the fees waits for a lower price, or nothing is bought under the average.
/// Every sale is reduce-only. The owner alone picks the leverage and the rules, pauses, closes and changes the bot.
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
    address internal constant FREE = address(0x803);

    uint32 public constant MAX_LEVERAGE = 5;
    uint64 public constant MAX_AGE_MS = 5_000; // HyperCore data older than this is not used
    uint64 public constant MAX_WAIT_MS = 30_000; // the longest an order may be on its way
    uint256 public constant MIN_ORDER = 10e6; // dollars with 6 decimals
    uint256 public constant MAX_ABOVE_BPS = 100; // a buy pays at most 1% over the mark price
    uint256 public constant MAX_GAP_BPS = 200; // and only while mark and oracle are within 2%
    uint256 public constant MIN_GAIN_BPS = 20; // take profit is never less than 0.2% over the average entry: more than two trading fees
    uint64 public constant MARGIN_WAIT_MS = 15_000; // nothing else is sent this long after margin was added
    uint64 internal constant ANSWER_GAS = 100_000;

    address public immutable owner;
    address public immutable account; // the HyperCore account it trades on
    uint32 public immutable asset; // the perp's index on HyperCore. A wrong one, or wrong decimals, cannot be corrected later
    uint256 public immutable toE8; // from HyperCore's raw price to 8 decimals
    uint256 public immutable maxLeverage; // the exchange's own maximum for this perp: half of 1/this is the maintenance margin

    address public bot;
    uint32 public leverage = 1;
    bool public paused;
    /// Dollars of orders the bot may still send, 6 decimals. An order counts in full at its worst price, also if it is not filled.
    uint256 public allowance;
    /// How many buys were sent. The next one must name this number, so the same buy cannot go out twice.
    uint64 public buys;
    uint64 public lastDeadline;

    /// Take profit. Gain on the margin put in, as the exchange shows it: at 2x, 2000 (20%) is a price 10% over the average entry. 0 = off.
    uint32 public targetBps;
    /// Which part of the long a take-profit sells, 10000 = all of it.
    uint16 public partBps;
    /// Safety brake: acts while the distance to liquidation is under this part of a fresh long's distance. 0 = off.
    uint16 public brakeBps;
    /// Dollars of free money the bot may still add to the long as margin, 6 decimals.
    uint256 public marginAllowance;
    /// How many sales the bot sent, of both kinds.
    uint64 public sells;

    /// What a rule is in the middle of: from how much, down to how much, begun at which mark price. `at` = 0: nothing.
    struct Step {
        uint64 from;
        uint64 goal;
        uint64 at;
    }

    Step public taking;
    Step public braking;

    enum Rule {
        Take,
        Brake,
        Trend
    }

    struct Close {
        uint64 size;
        uint64 sentAt;
        uint64 deadline;
    }

    /// A slow average of the oracle's price, kept here because no contract can look into the past. Anybody may call `observe`, the price is
    /// always HyperCore's. It counts once a whole window has been watched, and not if nobody looked for a tenth of the window.
    uint32 public avgHours; // the window; 0 = off
    uint256 public average; // 8 decimals
    uint64 public avgSince;
    uint64 public avgAt;

    /// Buy the dip: `holdBps` of the fees waits until the price is `dipBps` under the average. 0 = off.
    uint16 public dipBps;
    uint16 public holdBps;
    /// Dollars of margin that wait, 6 decimals.
    uint256 public waiting;
    /// Trend: buys only while the price is `trendBps` over the average, and may sell all while it is as far under it. 0 = off.
    uint16 public trendBps;
    /// Hours without a buy after such a sale.
    uint32 public restHours;
    uint64 public trendSoldAt;

    Close[] internal _closes;
    /// The questions sent by `ask`. An answer to anything else is refused.
    mapping(bytes32 intent => bool) public asked;

    event Bought(uint64 indexed number, uint128 cloid, uint64 size, uint64 limitPrice, uint64 deadline, bytes32 intent);
    event Closing(
        uint64 indexed number, uint128 cloid, uint64 size, uint64 limitPrice, uint64 deadline, bytes32 intent
    );
    event Sold(
        uint64 indexed number, Rule rule, uint128 cloid, uint64 size, uint64 limitPrice, uint64 deadline, bytes32 intent
    );
    event MarginAdded(uint256 dollars, bytes32 intent);
    event TakeProfitSet(uint32 targetBps, uint16 partBps);
    event BrakeSet(uint16 brakeBps, uint256 marginAllowance);
    event AverageSet(uint32 window);
    event Observed(uint256 price, uint256 average);
    event DipSet(uint16 dipBps, uint16 holdBps);
    event TrendSet(uint16 trendBps, uint32 restHours);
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

    constructor(address owner_, address account_, address bot_, uint32 asset_, uint8 szDecimals, uint8 maxLeverage_, uint256 allowance_) {
        if (block.chainid != CHAIN) revert WrongChain();
        if (owner_ == address(0) || account_ == address(0)) revert Refused("zero address");
        if (szDecimals > 6) revert Refused("size decimals");
        if (maxLeverage_ < 3) revert Refused("the exchange's maximum leverage");
        (owner, account, asset, maxLeverage) = (owner_, account_, asset_, maxLeverage_);
        toE8 = 10 ** (2 + szDecimals);
        _setBot(bot_);
        allowance = allowance_;
        emit AllowanceSet(allowance_);
        REGISTRY.setLink(uint256(uint160(account_)));
    }

    // ---- The bot ----

    /// Buys `size` at `limitPrice` or better, at once or not at all. Size and price have 8 decimals.
    /// Its reads must be declared in the transaction's access list.
    /// With a dip rule or a trend rule it takes less, or nothing: see `buyable`.
    function buy(uint64 number, uint64 size, uint64 limitPrice, uint64 deadline) external returns (bytes32) {
        return _buy(number, size, limitPrice, deadline, false);
    }

    /// The same with the fees that waited for a lower price. The limit has to be under the owner's price too.
    function buyDip(uint64 number, uint64 size, uint64 limitPrice, uint64 deadline) external returns (bytes32) {
        return _buy(number, size, limitPrice, deadline, true);
    }

    function _buy(uint64 number, uint64 size, uint64 limitPrice, uint64 deadline, bool dip) internal returns (bytes32 intent) {
        if (msg.sender != bot) revert NotBot();
        if (paused) revert IsPaused();
        if (number != buys) revert Refused("not the next buy");
        _inTime(deadline);
        uint256 mark = _saneMark();
        if (uint256(limitPrice) * 10_000 > mark * (10_000 + MAX_ABOVE_BPS)) revert Refused("price too high");
        uint256 dollars = (uint256(size) * limitPrice + 1e10 - 1) / 1e10;
        if (uint256(size) * limitPrice < MIN_ORDER * 1e10) revert Refused("under $10");
        if (dollars > allowance) revert Refused("over the allowance");

        Position memory p = _position();
        if (p.held < 0) revert Refused("a short is open");
        if (p.set != leverage || !p.isolated) revert Refused("leverage not set on HyperCore");
        if (_inDanger(p, mark)) revert Refused("too close to liquidation");
        if (dip || dipBps != 0 || trendBps != 0) {
            uint256 margin = (dollars + leverage - 1) / leverage;
            (uint256 most, uint256 free) = _mayBuy(dip, _max(mark, limitPrice));
            if (margin > most) revert Refused("those fees have to wait");
            if (dip) waiting = holdBps == 10_000 ? 0 : _min(waiting, free) - margin;
            else if (dipBps != 0) waiting += (margin * holdBps) / (10_000 - holdBps);
        }
        // An old step is over: nothing is left of the long, none of it was sold, or the danger is gone.
        if (taking.at != 0) {
            if (p.held == 0 || _size(p) >= taking.from) delete taking;
            else taking.goal = type(uint64).max; // what is left of that sale is not made up for
        }
        if (braking.at != 0) delete braking;

        allowance -= dollars;
        buys = number + 1;
        lastDeadline = deadline;
        uint128 cloid = buyCloid(number);
        intent = _send(_order(true, size, limitPrice, deadline, cloid));
        emit Bought(number, cloid, size, limitPrice, deadline, intent);
    }

    /// Sells, reduce-only, at once or not at all. `brake` says which rule is meant, and `sellable` how much it allows and at which price
    /// at worst. The limit may also never be more than 1% under the mark. Needs an access list like `buy`.
    function sell(uint64 number, bool brake, uint64 size, uint64 limitPrice, uint64 deadline) external returns (bytes32) {
        return _sell(number, brake ? Rule.Brake : Rule.Take, size, limitPrice, deadline);
    }

    /// The same by the trend rule: all of the long, or less if there are not enough buyers.
    function sellTrend(uint64 number, uint64 size, uint64 limitPrice, uint64 deadline) external returns (bytes32) {
        return _sell(number, Rule.Trend, size, limitPrice, deadline);
    }

    function _sell(uint64 number, Rule rule, uint64 size, uint64 limitPrice, uint64 deadline) internal returns (bytes32 intent) {
        if (msg.sender != bot) revert NotBot();
        if (paused) revert IsPaused();
        if (number != sells) revert Refused("not the next sale");
        _inTime(deadline);
        uint256 mark = _saneMark();
        Position memory p = _position();
        (uint64 most, uint64 floor, Step memory step) = _allowed(rule, p, mark);
        if (limitPrice < floor) revert Refused("price too low");
        if (size == 0 || size > most || size % (1e10 / toE8) != 0) revert Refused("size");
        // the exchange's own minimum, which does not count for the end of a long
        if (uint256(size) * limitPrice < MIN_ORDER * 1e10 && size != _size(p)) revert Refused("under $10");

        if (rule == Rule.Brake) braking = step;
        else if (rule == Rule.Take) taking = step;
        else trendSoldAt = uint64(block.timestamp);
        sells = number + 1;
        lastDeadline = deadline;
        uint128 cloid = sellCloid(number);
        intent = _send(_order(false, size, limitPrice, deadline, cloid));
        emit Sold(number, rule, cloid, size, limitPrice, deadline, intent);
    }

    /// Adds free money of the account to the long's margin. Never takes any out: the exchange frees the margin of what is sold, so without
    /// this a sale would not move the liquidation price. Only in danger, only up to a fresh long's margin, only within the owner's dollars.
    function addMargin(uint64 dollars) external returns (bytes32 intent) {
        if (msg.sender != bot) revert NotBot();
        if (paused) revert IsPaused();
        uint64 time = _quiet();
        Position memory p = _position();
        uint256 missing = _missing(p, _saneMark());
        if (dollars == 0 || dollars > missing) revert Refused("more margin than is missing");
        if (dollars > marginAllowance) revert Refused("over the margin allowance");
        if (dollars > abi.decode(_read(FREE, abi.encode(account), 32), (uint64))) revert Refused("not that much is free");
        marginAllowance -= dollars;
        lastDeadline = time + MARGIN_WAIT_MS;
        if (uint256(dollars) * 100 >= missing * 95) delete braking; // the long is as good as fresh: the next danger is a new one
        intent = _send(abi.encodePacked(hex"01010002", abi.encode(asset, true, true, dollars)));
        emit MarginAdded(dollars, intent);
    }

    /// Adds HyperCore's oracle price to the average. Anybody may, at most 50 times in a window, so nobody can pick many good moments.
    /// It needs an access list with the oracle's price.
    function observe() external {
        uint64 window = _window();
        (, uint64 time) = CORE.requireLive(MAX_AGE_MS);
        uint256 price = _price(ORACLE);
        if (avgAt == 0 || time > avgAt + window / 10) {
            (average, avgSince) = (price, time); // the first look, or nobody looked for too long: from the start
        } else {
            uint64 past = time - avgAt;
            if (past < window / 50) revert Refused("looked already");
            uint256 span = _min(time - avgSince, window);
            average = (average * (span - past) + price * past) / span;
        }
        avgAt = time;
        emit Observed(price, average);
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
        if (_position().held != 0) revert Refused("a position is open");
        delete taking;
        delete braking;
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

    /// Both 0 switches it off. The bot decides when it looks, never at which gain or how much.
    function setTakeProfit(uint32 targetBps_, uint16 partBps_) external onlyOwner {
        if ((targetBps_ == 0) != (partBps_ == 0) || partBps_ > 10_000 || targetBps_ > 1_000_000) {
            revert Refused("target and part");
        }
        (targetBps, partBps) = (targetBps_, partBps_);
        delete taking;
        emit TakeProfitSet(targetBps_, partBps_);
    }

    /// 0 switches the brake off. `dollars`: how much free money the bot may add as margin in all.
    function setBrake(uint16 brakeBps_, uint256 dollars) external onlyOwner {
        if (brakeBps_ > 9_000) revert Refused("at most 90%");
        (brakeBps, marginAllowance) = (brakeBps_, dollars);
        delete braking;
        emit BrakeSet(brakeBps_, dollars);
    }

    /// The window of the slow average, 1 to 2400 hours, 0 = off. It starts from nothing, and the rules that need it wait for a whole window.
    function setAverage(uint32 window) external onlyOwner {
        if (window > 2_400) revert Refused("at most 2400 hours");
        if (window == 0 && (dipBps != 0 || trendBps != 0)) revert Refused("a rule needs the average");
        (avgHours, average, avgSince, avgAt) = (window, 0, 0, 0);
        emit AverageSet(window);
    }

    /// `hold` of the fees (10000 = all) waits until the price is `below` under the average. Both 0 switches it off. Every call starts anew:
    /// what waited so far does not wait any more.
    function setDip(uint16 below, uint16 hold) external onlyOwner {
        if ((below == 0) != (hold == 0) || below > 5_000 || hold > 10_000) revert Refused("price and part");
        if (below != 0 && avgHours == 0) revert Refused("a rule needs the average");
        if (below != 0 && trendBps != 0) revert Refused("dip and trend want the opposite");
        (dipBps, holdBps, waiting) = (below, hold, 0);
        emit DipSet(below, hold);
    }

    /// `band` is at least 1%, and `rest` at least one hour, so that nobody can make the box buy and sell in turns. Both 0 switches it off.
    function setTrend(uint16 band, uint32 rest) external onlyOwner {
        if ((band == 0) != (rest == 0) || (band != 0 && band < 100) || band > 5_000 || rest > 2_400) revert Refused("band and rest");
        if (band != 0 && avgHours == 0) revert Refused("a rule needs the average");
        if (band != 0 && dipBps != 0) revert Refused("dip and trend want the opposite");
        (trendBps, restHours) = (band, rest);
        emit TrendSet(band, rest);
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

    function sellCloid(uint64 number) public view returns (uint128) {
        return uint128(uint256(keccak256(abi.encode(CHAIN, address(this), "sell", number))));
    }

    /// The owner's rules and how many sales there were, in one look.
    function rules()
        external
        view
        returns (uint32 targetBps_, uint16 partBps_, uint16 brakeBps_, uint256 marginAllowance_, uint64 sells_)
    {
        return (targetBps, partBps, brakeBps, marginAllowance, sells);
    }

    /// What `sell` would take now: at most this size, at this price or better. Refuses with the reason when it is not the time.
    function sellable(bool brake) external view returns (uint64 size, uint64 limitPrice) {
        CORE.requireLive(MAX_AGE_MS);
        Position memory p = _position();
        (size, limitPrice,) = brake ? _brake(p, _saneMark()) : _profit(p, _saneMark());
    }

    /// The same for `sellTrend`.
    function sellableTrend() external view returns (uint64 size, uint64 limitPrice) {
        CORE.requireLive(MAX_AGE_MS);
        (size, limitPrice,) = _allowed(Rule.Trend, _position(), _saneMark());
    }

    /// How many dollars of margin `buy` or `buyDip` would take now. Refuses with the reason when it is not the time.
    function buyable(bool dip) external view returns (uint256 most) {
        CORE.requireLive(MAX_AGE_MS);
        (most,) = _mayBuy(dip, _saneMark());
    }

    /// The average and the two rules that need it, in one look. `ready`: the average counts now.
    function signals()
        external
        view
        returns (uint32 hours_, uint256 average_, uint64 at, bool ready, uint16 dip, uint16 hold, uint256 waiting_, uint16 trend, uint32 rest, uint64 soldAt)
    {
        (, uint64 time) = CORE.requireLive(MAX_AGE_MS);
        return (avgHours, average, avgAt, _ready(time), dipBps, holdBps, waiting, trendBps, restHours, trendSoldAt);
    }

    /// The margin that is missing now, as `addMargin` sees it.
    function missingMargin() external view returns (uint256) {
        CORE.requireLive(MAX_AGE_MS);
        return _missing(_position(), _saneMark());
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
        return (_size(_long(_position())), _tickUp((_price(MARK) * (10_000 - belowBps)) / 10_000));
    }

    function askCost() public view returns (uint256) {
        return (REGISTRY.callbackCostOf(_cancel(), ANSWER_GAS, _askPrice()) * 3 + 1) / 2;
    }

    // ---- Inside ----

    function _askPrice() internal view returns (uint64) {
        return uint64(REGISTRY.minCallbackGasPrice() * 2);
    }

    /// HyperCore's data is fresh, and the last order is over: filled and in the position by now, or expired.
    function _quiet() internal view returns (uint64 timeMs) {
        (, timeMs) = CORE.requireLive(MAX_AGE_MS);
        if (timeMs <= lastDeadline) revert Refused("the last order is still on its way");
    }

    function _inTime(uint64 deadline) internal view {
        uint64 time = _quiet();
        if (deadline <= time || deadline > time + MAX_WAIT_MS) revert Refused("deadline");
    }

    /// The mark price, while it is near the oracle's.
    function _saneMark() internal view returns (uint256 mark) {
        mark = _price(MARK);
        uint256 oracle = _price(ORACLE);
        if ((mark > oracle ? mark - oracle : oracle - mark) * 10_000 > oracle * MAX_GAP_BPS) {
            revert Refused("mark and oracle too far apart");
        }
    }

    // ---- The rules ----

    function _window() internal view returns (uint64) {
        if (avgHours == 0) revert Refused("the average is off");
        return uint64(avgHours) * 3_600_000;
    }

    function _ready(uint64 time) internal view returns (bool) {
        uint64 window = uint64(avgHours) * 3_600_000;
        return avgAt != 0 && time >= avgSince + window && time <= avgAt + window / 10;
    }

    function _average() internal view returns (uint256) {
        _window();
        (, uint64 time) = CORE.requireLive(MAX_AGE_MS);
        if (!_ready(time)) revert Refused("the average is not ready");
        return average;
    }

    /// How much margin a buy may take now, and what is free on the account. `price`: the worst it would pay.
    function _mayBuy(bool dip, uint256 price) internal view returns (uint256 most, uint256 free) {
        if (dip && dipBps == 0) revert Refused("the dip rule is off");
        if (dipBps == 0 && trendBps == 0) return (type(uint256).max, 0);
        if (trendBps != 0) {
            if (_min(_price(MARK), _price(ORACLE)) * 10_000 < _average() * (10_000 + trendBps)) revert Refused("the trend is not up");
            if (block.timestamp < uint256(trendSoldAt) + uint256(restHours) * 1 hours) revert Refused("resting after a sale");
            return (type(uint256).max, 0);
        }
        free = abi.decode(_read(FREE, abi.encode(account), 32), (uint64));
        uint256 held = holdBps == 10_000 ? free : _min(waiting, free);
        if (dip) {
            if (_max(price, _price(ORACLE)) * 10_000 > _average() * (10_000 - dipBps)) revert Refused("the price is not low enough");
            return (held, free);
        }
        // what is bought now has its waiting part beside it: both together come out of the free money that does not wait yet
        return (((free - held) * (10_000 - holdBps)) / 10_000, free);
    }

    function _allowed(Rule rule, Position memory p, uint256 mark) internal view returns (uint64 size, uint64 floor, Step memory step) {
        if (rule == Rule.Brake) return _brake(p, mark);
        if (rule == Rule.Take) return _profit(p, mark);
        if (trendBps == 0) revert Refused("the trend rule is off");
        size = _size(_long(p));
        if (_max(mark, _price(ORACLE)) * 10_000 > _average() * (10_000 - trendBps)) revert Refused("the trend is not down");
        floor = _tickUp((mark * (10_000 - MAX_ABOVE_BPS)) / 10_000);
    }

    /// Take profit: the owner's part, at the owner's gain over the average entry or better. What was not filled may be tried again.
    /// After that the price has to rise by the same gain once more, or the same profit would be taken again and again.
    function _profit(Position memory p, uint256 mark) internal view returns (uint64 size, uint64 floor, Step memory step) {
        if (targetBps == 0) revert Refused("take profit is off");
        uint256 held = _size(_long(p));
        uint256 gain = targetBps / leverage; // on the price
        if (gain < MIN_GAIN_BPS) gain = MIN_GAIN_BPS;
        uint256 least = (p.cost * 1e10 * (10_000 + gain)) / (held * 10_000) + 1;
        step = taking;
        if (step.at != 0 && held > step.goal && held <= step.from && (held - step.goal) * mark >= MIN_ORDER * 1e10) {
            size = uint64(held - step.goal);
        } else {
            uint256 again = (step.at * (10_000 + gain)) / 10_000;
            if (again > least) least = again;
            uint256 lot = 1e10 / toE8;
            size = uint64((held * partBps) / 10_000 / lot * lot);
            step = Step(uint64(held), uint64(held) - size, uint64(mark));
        }
        if (mark < least) revert Refused("the target is not reached");
        floor = _tickUp(_max(least, (mark * (10_000 - MAX_ABOVE_BPS)) / 10_000));
    }

    /// Safety brake: down to the size a fresh long would have with the money that is still in this one.
    /// The sold part's margin comes free and has to be added again. Until that is done, or the price fell 5% more, no further step starts:
    /// the distance alone would allow sale after sale.
    function _brake(Position memory p, uint256 mark) internal view returns (uint64 size, uint64 floor, Step memory step) {
        if (brakeBps == 0) revert Refused("the brake is off");
        uint256 held = _size(_long(p));
        if (!_inDanger(p, mark)) revert Refused("far enough from liquidation");
        step = braking;
        if (step.at == 0 || held > step.from || mark * 100 <= uint256(step.at) * 95) {
            uint256 lot = 1e10 / toE8;
            int256 left = int256((held * mark) / 1e10) + p.raw;
            uint256 goal = left > 0 ? (uint256(left) * leverage * 1e10) / mark / lot * lot : 0;
            // not less than the exchange takes; a little over it, because the limit is under the mark
            uint256 least = ((MIN_ORDER * 102 * 1e8) / mark / lot + 1) * lot;
            if (goal + least > held) goal = held > least ? held - least : 0;
            step = Step(uint64(held), uint64(goal), uint64(mark));
        }
        if (held <= step.goal) revert Refused("sold already, margin has to be added");
        size = uint64(held - step.goal);
        floor = _tickUp((mark * (10_000 - MAX_ABOVE_BPS)) / 10_000);
    }

    /// Is the distance to liquidation under the owner's part of a fresh long's distance? Both relative to the price, times 1e18.
    /// Without borrowed money (1x) there is no such price and no danger.
    function _inDanger(Position memory p, uint256 mark) internal view returns (bool) {
        if (brakeBps == 0 || leverage == 1 || p.held <= 0 || p.raw >= 0) return false;
        uint256 m = (1e18 * (2 * maxLeverage)) / (2 * maxLeverage - 1);
        uint256 used = (uint256(-int256(p.raw)) * m * 1e10) / (uint256(_size(p)) * mark);
        uint256 fresh = 1e18 - (m * (leverage - 1)) / leverage;
        return used >= 1e18 || (1e18 - used) * 10_000 < fresh * brakeBps;
    }

    /// Up to the margin of a fresh long of this size.
    function _missing(Position memory p, uint256 mark) internal view returns (uint256) {
        if (!_inDanger(p, mark)) revert Refused("far enough from liquidation");
        uint256 value = (uint256(_size(p)) * mark) / 1e10;
        int256 missing = int256(value / leverage) - (int256(value) + p.raw);
        if (missing <= 0) revert Refused("no margin is missing");
        return uint256(missing);
    }

    function _long(Position memory p) internal pure returns (Position memory) {
        if (p.held <= 0) revert Refused("no long is open");
        return p;
    }

    /// With 8 decimals
    function _size(Position memory p) internal view returns (uint64) {
        return p.held <= 0 ? 0 : uint64(uint256(int256(p.held)) * (1e10 / toE8));
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    function _max(uint256 a, uint256 b) internal pure returns (uint256) {
        return a > b ? a : b;
    }

    /// Up to the next price HyperCore takes: at most 6 - szDecimals decimals and 5 digits that count, whole numbers always.
    function _tickUp(uint256 price) internal view returns (uint64) {
        uint256 step = toE8;
        while (price / step >= 100_000 && step < 1e8) step *= 10;
        return uint64(((price + step - 1) / step) * step);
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

    /// The only ways out are here: a leverage, an order for `asset`, margin put into its long, and (in `ask`) a cancel.
    /// No transfer can be built, and no margin can be taken out.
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

    struct Position {
        int64 held; // HyperCore's own steps
        uint64 cost; // what it was bought for, 6 decimals
        int64 raw; // its margin minus the cost: below zero is borrowed
        uint32 set; // leverage
        bool isolated;
    }

    function _position() internal view returns (Position memory) {
        return abi.decode(_read(POSITION, abi.encode(account, asset), 160), (Position));
    }
}
