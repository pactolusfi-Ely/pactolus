// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {FullMath} from "./lib/FullMath.sol";

interface IPactolusInnerCheck { function check(uint160 sqrtPriceX96) external view returns (uint160); }
interface IPactolusKeeperOf { function keeper() external view returns (address); }

/// @title PactolusCheckV9
/// @notice The second key's price check. A vault names it in its `oracle` slot and asks it whenever it needs a price:
///         for deposits, compounding and the keeper's moves (rebalance, redeploy), and before its slow prices follow a
///         new reference. Withdrawals, income claims and stop orders do not ask it.
///
///         ONE RULE. The price must be within `bandBps` of the price the second key posted for that vault, taken no more
///         than `maxAge` ago. So a vault trusts a price only when both keys agree: the keeper's reference and this one.
///         The second key runs on another machine and reads the market itself (keeper/prices.js).
///
///         ONLY WITH A PRICE FROM OUTSIDE. A price read from the vault's own pool is no second opinion: whoever moves the pool
///         moves both keys. So the check says no for every vault until the admin has named it (setOutsidePrice), and the
///         admin names only vaults whose pair the second key prices somewhere else. The contract cannot see where a posted
///         price comes from; what it enforces is that nothing happens where nobody has looked. Vaults that anyone may open
///         start without. The admin takes a name off the list at once; deposits and moves then wait, withdrawals do not.
///
///         What each key can do:
///         - The keeper key alone cannot make a vault act at a price the market does not have, for however long it has
///           walked or held the vault's reference.
///         - The second key alone moves nothing. By posting nothing, or a wrong price, it delays deposits and moves.
///         - Both together are held only by the vault's own limits, and by `inner` (PactolusOracleV9) where there is one.
///         - A vault whose keeper is the second key gets no yes: one key would hold both roles.
///         - Neither key can name a vault.
///
///         The admin takes the second key away at once, and names another one `delay` after announcing it. Prices of an
///         earlier key do not count. Apart from that and the named vaults nothing can change.
///         Any vault with a `keeper()` can use it: a price is just the sqrt price of the vault's own pool (Q96).
contract PactolusCheckV9 {
    address public immutable admin;
    address public immutable inner;    // optional: another check that must agree as well (0 = none)
    uint32 public immutable delay;
    uint32 public immutable maxAge;
    uint16 public immutable bandBps;

    address public signer;             // the second key (0 = taken away: every vault waits)
    uint64 public signerSince;
    address public pendingSigner;
    uint64 public signerReadyAt;

    struct Mark { uint160 sqrtPriceX96; uint64 at; }
    mapping(address => Mark) public marks;
    mapping(address => bool) public outsidePrice; // vault => the second key's price for it comes from outside its pool

    event Posted(address indexed vault, uint160 sqrtPriceX96, uint64 at);
    event OutsidePrice(address indexed vault, bool on);
    event SignerQueued(address indexed signer, uint64 readyAt);
    event SignerChanged(address indexed signer);

    error BadConfig();
    error NotAllowed();
    error NotReady();
    error NoOutsidePrice();   // not a vault the admin has named
    error NoFreshPrice();     // deposits and moves are paused until the second key posts again
    error CheckDisagrees();   // the pool is away from the second key's price
    error OneKeyForBoth();

    constructor(address _admin, address _signer, address _inner, uint32 _delay, uint32 _maxAge, uint16 _bandBps) {
        if (_admin == address(0) || _signer == address(0) || _signer == _admin || _delay < 1 hours || _delay > 30 days
            || _maxAge < 1 minutes || _maxAge > 1 hours || _bandBps < 10 || _bandBps > 500
            || (_inner != address(0) && _inner.code.length == 0)) revert BadConfig();
        (admin, inner, delay, maxAge, bandBps) = (_admin, _inner, _delay, _maxAge, _bandBps);
        (signer, signerSince) = (_signer, uint64(block.timestamp));
        emit SignerChanged(_signer);
    }

    /// @notice The second key's prices of these vaults' pools, `at` the block time they were read. A price counts from
    ///         then, not from when this arrives, and never replaces a later one.
    function post(address[] calldata vaults, uint160[] calldata prices, uint64 at) external {
        if (msg.sender != signer) revert NotAllowed();
        if (vaults.length != prices.length || at > block.timestamp) revert BadConfig();
        for (uint256 i; i < vaults.length; i++) {
            if (at <= marks[vaults[i]].at) continue;
            marks[vaults[i]] = Mark(prices[i], at);
            emit Posted(vaults[i], prices[i], at);
        }
    }

    /// @notice Asked by a vault about a price of its own pool: reverts, or returns the second key's price.
    function check(uint160 sqrtPriceX96) external view returns (uint160) { return checkFor(msg.sender, sqrtPriceX96); }

    function checkFor(address vault, uint160 sqrtPriceX96) public view returns (uint160 price) {
        if (!outsidePrice[vault]) revert NoOutsidePrice();
        Mark memory m = marks[vault];
        price = m.sqrtPriceX96;
        if (price == 0 || m.at < signerSince || block.timestamp > uint256(m.at) + maxAge || signer == address(0)) revert NoFreshPrice();
        if (IPactolusKeeperOf(vault).keeper() == signer) revert OneKeyForBoth();
        if (!_within(price, sqrtPriceX96)) revert CheckDisagrees();
        if (inner != address(0)) IPactolusInnerCheck(inner).check(sqrtPriceX96);
    }

    /// @notice For the app and the keeper: would the vault pass at this price now, and if not, the error it would give.
    function passes(address vault, uint160 sqrtPriceX96) external view returns (bool ok, bytes4 why) {
        try this.checkFor(vault, sqrtPriceX96) returns (uint160) { ok = true; } catch (bytes memory e) { why = bytes4(e); }
    }

    // ------------------------------------------------------------------ admin
    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAllowed();
        _;
    }

    /// @notice Name vaults whose pair the second key prices outside their own pool, or take them off again. Both at once.
    function setOutsidePrice(address[] calldata vaults, bool on) external onlyAdmin {
        for (uint256 i; i < vaults.length; i++) {
            outsidePrice[vaults[i]] = on;
            emit OutsidePrice(vaults[i], on);
        }
    }

    /// @notice Lost or stolen second key: from now on it says nothing, and what it said does not count.
    function removeSigner() external onlyAdmin {
        signer = address(0);
        emit SignerChanged(address(0));
    }

    function proposeSigner(address s) external onlyAdmin {
        if (s == address(0) || s == admin) revert BadConfig();
        (pendingSigner, signerReadyAt) = (s, uint64(block.timestamp + delay));
        emit SignerQueued(s, signerReadyAt);
    }

    function applySigner() external onlyAdmin {
        if (signerReadyAt == 0 || block.timestamp < signerReadyAt) revert NotReady();
        (signer, signerSince) = (pendingSigner, uint64(block.timestamp));
        (pendingSigner, signerReadyAt) = (address(0), 0);
        emit SignerChanged(signer);
    }

    function cancelSigner() external onlyAdmin {
        (pendingSigner, signerReadyAt) = (address(0), 0);
        emit SignerQueued(address(0), 0);
    }

    /// @dev is price b within ±bandBps of price a (sqrt prices in, prices compared); as PactolusMathV9.within
    function _within(uint160 a, uint160 b) internal view returns (bool) {
        uint256 q = 1 << 96;
        uint256 r = FullMath.mulDiv(b, q, a);
        if (r > 2 * q) return false;
        r = FullMath.mulDiv(r, r, q);
        uint256 dev = q * bandBps / 10_000;
        return r <= q + dev && r >= q - dev;
    }
}
