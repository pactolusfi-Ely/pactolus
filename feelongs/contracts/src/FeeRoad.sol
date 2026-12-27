// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IERC20 {
    function balanceOf(address who) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address to, uint256 amount) external returns (bool);
}

interface IRouter {
    function outboundTransfer(address token, address to, uint256 amount, uint256, uint256, bytes calldata data)
        external
        payable
        returns (bytes memory);
}

interface ICircleDeposit {
    function depositFor(address recipient, uint256 amount, uint32 destinationDex) external;
}

/// @title FeeRoad: USDC goes in on Elysium and comes out on one Hyperliquid account. TESTNET only.
/// @notice One per account, at the same address on both chains (CREATE2 through the usual deployer, salt 0).
///         - On Elysium `push` sends all its USDC to itself on HyperEVM, through Elysium's own bridge.
///         - On HyperEVM `push` hands all its USDC to Circle's deposit contract, for `account`'s perp balance.
///         Anybody may push, and a push can only pay `account`. No bot has a say here, and nothing can be upgraded.
///
///         `account` is the owner's own wallet, or the owner's HomeAccount.
///
///         IF THE WAY IS BLOCKED (Circle refuses the account or changes its contract, the bridge refuses, the Hyperliquid account
///         never comes to exist) `owner`, and nobody else, can `exit`: everything of one token leaves to an address it names.
///         It names one because a blocked account cannot receive USDC itself. The name stands in the owner's own transaction, so it
///         takes the owner's key to choose it, the same key that owns the money at the end of the road anyway.
///         `stop` holds the road still, so that no stranger's push gets in between.
contract FeeRoad {
    uint256 internal constant ELYSIUM = 99801;
    uint256 internal constant HYPER_EVM = 998;

    IERC20 internal constant ELYSIUM_USDC = IERC20(0x7D29d8047B905000459c0E80c34a26CeedcB47b2);
    IERC20 internal constant USDC = IERC20(0x2B3370eE501B4a559b57D449569354196457D8Ab);
    IRouter internal constant ROUTER = IRouter(0x89659883a9d980925733B0A698F117AAb65ac718); // on Elysium
    ICircleDeposit internal constant CIRCLE = ICircleDeposit(0x0B80659a4076E9E93C7DbE0f10675A16a3e5C206);
    address internal constant USDC_SYSTEM = 0x2000000000000000000000000000000000000000;
    address internal constant USER_EXISTS = 0x0000000000000000000000000000000000000810;
    uint32 internal constant PERPS = 0;

    /// @notice Every trip has to be claimed on HyperEVM, so a stranger may not cut the money into crumbs.
    uint256 public constant MIN_TRIP = 5e6;

    /// @notice The wallet that may `exit` and `stop`, on both chains.
    address public immutable owner;
    /// @notice The one Hyperliquid account the money can go to.
    address public immutable account;
    /// @notice All USDC pushed on this chain so far.
    uint256 public moved;
    /// @notice While true nothing is pushed on this chain. Only `owner` changes it.
    bool public stopped;
    /// @notice False: on HyperEVM nothing is handed to Circle. See `setProven`.
    bool public proven;

    struct Trip {
        uint128 amount;
        uint64 time;
    }

    /// @notice Every push on this chain. On HyperEVM the bot's books are made from these: each one counts once.
    Trip[] public trips;

    /// @param trip on Elysium the bridge's number of the withdrawal, 0 on HyperEVM
    event Moved(uint256 amount, uint256 trip);
    event Exited(address indexed token, address indexed to, uint256 amount);
    event Stopped(bool stopped);

    error WrongChain();
    error BadAccount();
    error BadOwner();
    error TooLittle();
    error NotProven();
    error NoAccountYet();
    error NotMoved();
    error NotOwner();
    error IsStopped();
    error BadReceiver();
    error NotPaid();

    constructor(address owner_, address account_) {
        if (block.chainid != ELYSIUM && block.chainid != HYPER_EVM) revert WrongChain();
        // the ones Circle's contract refuses: money for them could never leave
        if (account_ == address(0) || account_ == address(CIRCLE) || account_ == USDC_SYSTEM) revert BadAccount();
        // A contract may not exist on the other chain to call `exit` there. A wallet can, on both.
        if (owner_ == address(0) || _isContract(owner_)) revert BadOwner();
        (owner, account) = (owner_, account_);
        proven = owner_ == account_;
    }

    /// @notice Sends everything one step on.
    function push() external returns (uint256 amount) {
        if (stopped) revert IsStopped();
        if (block.chainid == ELYSIUM) {
            amount = ELYSIUM_USDC.balanceOf(address(this));
            if (amount < MIN_TRIP) revert TooLittle();
            _note(amount);
            bytes memory trip = ROUTER.outboundTransfer(address(USDC), address(this), amount, 0, 0, "");
            if (ELYSIUM_USDC.balanceOf(address(this)) != 0) revert NotMoved();
            emit Moved(amount, abi.decode(trip, (uint256)));
        } else if (block.chainid == HYPER_EVM) {
            amount = USDC.balanceOf(address(this));
            if (amount == 0) revert TooLittle();
            // Circle takes a deposit for an account that does not exist, and then nobody is credited (seen on the testnet).
            if (!_exists(account)) revert NoAccountYet();
            if (!proven) revert NotProven();
            _note(amount);
            USDC.approve(address(CIRCLE), amount);
            CIRCLE.depositFor(account, amount, PERPS);
            if (USDC.balanceOf(address(this)) != 0) revert NotMoved();
            emit Moved(amount, 0);
        } else {
            revert WrongChain();
        }
    }

    function tripCount() external view returns (uint256) {
        return trips.length;
    }

    // ---- only `owner`, on this chain ----

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @notice Only for an account that is not the owner's wallet, and only counts on HyperEVM: the owner sent it a small amount through
    ///         Circle's contract, saw it arrive on Hyperliquid, and says so here. Circle's testnet passes nothing on to an address that has
    ///         no account on Hyperliquid's mainnet, without an error, and that money is gone.
    function setProven(bool yes) external onlyOwner {
        proven = yes;
    }

    /// @notice The safety exit. Takes all this road holds of `token` on this chain; address(0) is HYPE. It asks nobody else: no
    ///         bridge, no Circle deposit contract, no Hyperliquid account. It works while the road is stopped too.
    function exit(address token, address to) external onlyOwner returns (uint256 amount) {
        if (to == address(0) || to == address(this)) revert BadReceiver();
        amount = token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this));
        if (amount == 0) revert TooLittle();
        bool ok;
        bytes memory out;
        if (token == address(0)) {
            (ok,) = to.call{value: amount}("");
        } else {
            (ok, out) = token.call(abi.encodeCall(IERC20.transfer, (to, amount)));
            ok = ok && (out.length == 0 || (out.length >= 32 && abi.decode(out, (uint256)) == 1)); // some tokens answer nothing
        }
        if (!ok) revert NotPaid();
        emit Exited(token, to, amount);
    }

    /// @notice Holds the road still on this chain, or lets it go on.
    function stop(bool yes) external onlyOwner {
        stopped = yes;
        emit Stopped(yes);
    }

    function _note(uint256 amount) internal {
        moved += amount;
        trips.push(Trip(uint128(amount), uint64(block.timestamp)));
    }

    /// @dev a wallet that only borrows code (EIP-7702) still has its key and counts as a wallet
    function _isContract(address who) internal view returns (bool) {
        bytes memory code = who.code;
        return code.length != 0 && !(code.length == 23 && code[0] == 0xef && code[1] == 0x01 && code[2] == 0x00);
    }

    function _exists(address who) internal view returns (bool) {
        (bool ok, bytes memory out) = USER_EXISTS.staticcall{gas: 100_000}(abi.encode(who));
        return ok && out.length == 32 && abi.decode(out, (bool));
    }
}
