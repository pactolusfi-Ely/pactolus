// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FeeRoad, IERC20} from "./FeeRoad.sol";

/// @dev the parts of a PactolusVaultV9 this contract uses
interface IVault {
    function currency0() external view returns (address);
    function currency1() external view returns (address);
    function fee() external view returns (uint24);
    function tickSpacing() external view returns (int24);
    function hooks() external view returns (address);
    function poolManager() external view returns (address);
    function oracle() external view returns (address);
    function sqrtPrice() external view returns (uint160 sqrtP, int24 tick);
    function refSqrtPriceX96() external view returns (uint160);
    function refUpdatedAt() external view returns (uint64);
    function totalSupply() external view returns (uint256);
    function getTotalAmounts() external view returns (uint256, uint256);
    function balanceOf(address) external view returns (uint256);
    function transferFrom(address from, address to, uint256 v) external returns (bool);
    function compound() external;
    function setIncomeMode(bool on) external;
    function claimIncome(address to, uint256 min0, uint256 min1) external returns (uint256, uint256);
    function accFee0() external view returns (uint256);
    function accFee1() external view returns (uint256);
    function income0(address) external view returns (uint256);
    function income1(address) external view returns (uint256);
    function incomeSnap0(address) external view returns (uint256);
    function incomeSnap1(address) external view returns (uint256);
}

/// @dev the second key's price of a vault's pool (PactolusCheckV9). Reverts when it is old or away from the price given.
interface ISecondPrice {
    function checkFor(address vault, uint160 sqrtPriceX96) external view returns (uint160);
}

struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

struct SwapParams {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256);
    function settle() external payable returns (uint256);
    function take(address currency, address to, uint256 amount) external;
}

/// @title FeeBox: holds ONE user's shares of a Pactolus V9 HYPE/USDC vault, and sends only what they EARN to that user's FeeRoad.
/// @notice TESTNET, NOT AUDITED.
///
///         WHAT `collect` DOES, in one transaction: the vault pays out the fees these shares earned (its own income function, which
///         burns only shares worth those fees, after the vault's performance fee), the HYPE of it is sold for USDC in the vault's own
///         pool, and the USDC goes to the road. The bot calls it and gives a least amount. It chooses nothing else.
///
///         THE DEPOSIT. There is no function that turns parked shares into money: the box never withdraws from the vault, it only
///         claims income. And it checks the vault's sum itself: a claim that burned shares worth more than the fees earned is undone.
///         Shares can lose value when prices move, as in the vault without this box. Fees are not profit.
///         The bot should collect often, so that little waits.
///
///         PRICE GUARD of the sale. The vault's reference price (its keeper's key) must be at most 15 minutes old, the pool within 1%
///         of it, and the second key's price check must agree. The sale stops 1% below the reference or the pool, whichever is higher.
///         What does not fit stays here as HYPE for the next time.
///
///         THE OWNER takes shares, USDC, HYPE or anything else out at any time, all at once with `leave` or one by one with `take`. That
///         asks no bot, no price and no open vault. The road leads to the Hyperliquid account named at the start: the owner's wallet or
///         the owner's HomeAccount. Nobody else has any right here, and nothing can be upgraded.
contract FeeBox {
    uint256 internal constant ELYSIUM = 99801;
    address internal constant DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C; // the usual one for CREATE2
    uint256 internal constant Q96 = 2 ** 96;
    uint256 internal constant ACC = 1e36; // the vault's scale of fees per share
    uint256 public constant MAX_AGE = 15 minutes;
    uint256 public constant NEAR_BPS = 100;
    uint256 public constant IMPACT_BPS = 100;
    uint24 public constant MAX_POOL_FEE = 10_000; // 1%

    /// @notice Owns everything in here.
    address public immutable owner;
    /// @notice The Hyperliquid account the fees go to.
    address public immutable account;
    IVault public immutable vault;
    /// @notice The owner's FeeRoad. Worked out from its code, the owner and the account, so it cannot be somebody else's.
    address public immutable road;
    address public immutable usdc;
    IPoolManager internal immutable pool;
    uint24 internal immutable poolFee;
    int24 internal immutable tickSpacing;

    /// @notice May call `collect`, and nothing else. address(0): switched off.
    address public bot;
    /// @notice All USDC sent to the road so far.
    uint256 public sent;
    uint256 private _lock = 1;
    bool private _selling;

    event Parked(uint256 shares);
    event Collected(uint256 shares, uint256 hypeSold, uint256 usdcSent);
    event Taken(address indexed token, address indexed to, uint256 amount);
    event BotSet(address bot);

    error WrongChain();
    error BadOwner();
    error BadVault();
    error NotOwner();
    error NotBot();
    error Busy();
    error NoRoad();
    error OldPrice();
    error PriceMoved();
    error DepositTouched();
    error Slippage();
    error NothingYet();
    error BadReceiver();
    error NotPaid();
    error BadCallback();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier once() {
        if (_lock != 1) revert Busy();
        _lock = 2;
        _;
        _lock = 1;
    }

    /// @param vault_ a V9 vault of HYPE and USDC on a pool without a hook. Your shares lie in it: check that it is the one you mean.
    constructor(address owner_, address vault_, address bot_, address account_) {
        if (block.chainid != ELYSIUM) revert WrongChain();
        if (owner_ == address(0) || owner_ == bot_ || account_ == address(0) || account_ == bot_ || _isContract(owner_)) {
            revert BadOwner();
        }
        IVault v = IVault(vault_);
        address usdc_ = _usdc();
        if (v.currency0() != address(0) || v.currency1() != usdc_ || v.hooks() != address(0) || v.fee() > MAX_POOL_FEE) {
            revert BadVault();
        }
        (owner, vault, bot, usdc, account) = (owner_, v, bot_, usdc_, account_);
        (pool, poolFee, tickSpacing) = (IPoolManager(v.poolManager()), v.fee(), v.tickSpacing());
        bytes32 code = keccak256(abi.encodePacked(type(FeeRoad).creationCode, abi.encode(owner_, account_)));
        road = address(uint160(uint256(keccak256(abi.encodePacked(hex"ff", DEPLOYER, bytes32(0), code)))));
        v.setIncomeMode(true);
        emit BotSet(bot_);
    }

    /// @dev HYPE from the vault and the pool. A gift is treated like fees.
    receive() external payable {}

    // ---- the bot ----

    /// @notice Earned fees become USDC and go to the owner's road. Everything, or nothing if one of the checks fails.
    /// @param minUsdc least that has to be sent. It can only make the checks stricter.
    function collect(uint256 minUsdc) external once returns (uint256 amount) {
        if ((msg.sender != bot || bot == address(0)) && msg.sender != owner) revert NotBot();
        if (road.code.length == 0) revert NoRoad(); // the safety exit has to be there before any money is
        uint160 ref = vault.refSqrtPriceX96();
        uint256 burned = _claim(ref);
        uint256 sold;
        if (address(this).balance > 0) sold = _sell(ref, address(this).balance);
        amount = IERC20(usdc).balanceOf(address(this));
        if (amount == 0) revert NothingYet();
        if (amount < minUsdc) revert Slippage();
        sent += amount;
        _pay(usdc, road, amount);
        emit Collected(burned, sold, amount);
    }

    /// @dev Income the vault refuses to pay now is left for later; what is here already can still be sold.
    function _claim(uint160 ref) internal returns (uint256 burned) {
        uint256 shares = vault.balanceOf(address(this));
        (uint256 due0, uint256 due1) = (vault.income0(address(this)), vault.income1(address(this)));
        (uint256 from0, uint256 from1) = (vault.incomeSnap0(address(this)), vault.incomeSnap1(address(this)));
        uint256 perShare = _perShare(ref);
        try vault.claimIncome(address(this), 0, 0) {} catch { return 0; }
        burned = shares - vault.balanceOf(address(this));
        // What the vault's counter says these shares earned, against what the burned ones were worth. Both at the vault's reference.
        due0 += (vault.accFee0() - from0) * shares / ACC;
        due1 += (vault.accFee1() - from1) * shares / ACC;
        uint256 earned = _inUsdc(due0, ref) + due1;
        // The higher value of before and after: when hardly a share is left, the one after says nothing any more.
        uint256 after_ = _perShare(ref);
        uint256 worth = (after_ > perShare ? after_ : perShare) * burned / ACC;
        if (worth > earned + earned / 1000 + 2) revert DepositTouched();
    }

    /// @dev USDC per vault share at the reference, times ACC
    function _perShare(uint160 ref) internal view returns (uint256) {
        uint256 supply = vault.totalSupply();
        if (supply == 0) return 0;
        (uint256 all0, uint256 all1) = vault.getTotalAmounts();
        return (_inUsdc(all0, ref) + all1) * ACC / supply;
    }

    function _sell(uint160 ref, uint256 hype) internal returns (uint256 sold) {
        if (block.timestamp > uint256(vault.refUpdatedAt()) + MAX_AGE) revert OldPrice();
        (uint160 now_,) = vault.sqrtPrice();
        uint256 r = uint256(now_) * now_ / Q96;
        uint256 want = uint256(ref) * ref / Q96;
        if (r > want ? (r - want) * 10_000 > want * NEAR_BPS : (want - r) * 10_000 > want * NEAR_BPS) revert PriceMoved();
        ISecondPrice(vault.oracle()).checkFor(address(vault), now_);

        // 0.99498... = sqrt(1 - 1%): prices here are square roots
        uint160 limit = uint160(uint256(now_ > ref ? now_ : ref) * 994_987_437_106_620 / 1e15);
        _selling = true;
        bytes memory out = pool.unlock(abi.encode(hype, limit));
        _selling = false;
        uint256 got;
        (sold, got) = abi.decode(out, (uint256, uint256));
        // whatever the pool says: no worse than the limit and the pool's fee
        if (sold > hype || got < _inUsdc(sold, limit) * (1e6 - poolFee) / 1e6 * 9_999 / 10_000) revert Slippage();
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(pool) || !_selling) revert BadCallback();
        (uint256 hype, uint160 limit) = abi.decode(data, (uint256, uint160));
        PoolKey memory key = PoolKey(address(0), usdc, poolFee, tickSpacing, address(0));
        int256 delta = pool.swap(key, SwapParams(true, -int256(hype), limit), "");
        (int128 d0, int128 d1) = (int128(delta >> 128), int128(delta));
        if (d0 > 0 || d1 < 0) revert BadCallback();
        (uint256 paid, uint256 got) = (uint256(uint128(-d0)), uint256(uint128(d1)));
        if (paid > 0) pool.settle{value: paid}();
        if (got > 0) pool.take(usdc, address(this), got);
        return abi.encode(paid, got);
    }

    // ---- the owner ----

    /// @notice Put shares to work. Approve them to this box first. Fees earned until now go to the vault's holders, you included, so
    ///         that they do not count as earned in here. That also makes sure that the vault is open and its prices are fine.
    function park(uint256 shares) external onlyOwner once {
        vault.compound();
        if (!vault.transferFrom(msg.sender, address(this), shares)) revert NotPaid();
        emit Parked(shares);
    }

    /// @notice All shares go to `to`, and the USDC and HYPE that wait here. If one of those two cannot be sent it stays for `take`;
    ///         it never holds up the shares.
    function leave(address to) external onlyOwner once {
        _checkTo(to);
        uint256 shares = vault.balanceOf(address(this));
        if (shares > 0) _pay(address(vault), to, shares);
        emit Taken(address(vault), to, shares);
        address[2] memory rest = [usdc, address(0)];
        for (uint256 i; i < 2; i++) {
            uint256 n = _held(rest[i]);
            if (n > 0 && _tryPay(rest[i], to, n)) emit Taken(rest[i], to, n);
        }
    }

    /// @notice All this box holds of one token: vault shares, USDC, address(0) for HYPE, or anything that landed here by mistake.
    function take(address token, address to) external onlyOwner once returns (uint256 amount) {
        _checkTo(to);
        amount = _held(token);
        if (amount == 0) revert NothingYet();
        _pay(token, to, amount);
        emit Taken(token, to, amount);
    }

    /// @notice Another bot, or address(0) for none. Works at once.
    function setBot(address bot_) external onlyOwner {
        if (bot_ == owner) revert BadOwner();
        bot = bot_;
        emit BotSet(bot_);
    }

    // ---- inside ----

    function _usdc() internal pure virtual returns (address) {
        return 0x7D29d8047B905000459c0E80c34a26CeedcB47b2; // Elysium testnet
    }

    function _held(address token) internal view returns (uint256) {
        return token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
    }

    function _checkTo(address to) internal view {
        if (to == address(0) || to == address(this)) revert BadReceiver();
    }

    function _pay(address token, address to, uint256 amount) internal {
        if (!_tryPay(token, to, amount)) revert NotPaid();
    }

    function _tryPay(address token, address to, uint256 amount) internal returns (bool ok) {
        if (token == address(0)) {
            (ok,) = to.call{value: amount}("");
        } else {
            bytes memory out;
            (ok, out) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
            ok = ok && (out.length == 0 || (out.length >= 32 && abi.decode(out, (uint256)) == 1)); // garbage counts as no
        }
    }

    /// @dev HYPE in USDC at a square root price, rounded down
    function _inUsdc(uint256 hype, uint160 p) internal pure returns (uint256) {
        return hype * (uint256(p) * p / Q96) / Q96;
    }

    /// @dev a wallet that only borrows code (EIP-7702) still has its key and counts as a wallet
    function _isContract(address who) internal view returns (bool) {
        bytes memory code = who.code;
        return code.length != 0 && !(code.length == 23 && code[0] == 0xef && code[1] == 0x01 && code[2] == 0x00);
    }
}
