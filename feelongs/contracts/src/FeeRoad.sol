// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

interface IERC20 {
    function balanceOf(address who) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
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
///         Anybody may push. There is no owner, no setting, no upgrade and no other way out. Send it nothing but USDC.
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

    /// @notice The one Hyperliquid account the money can go to.
    address public immutable account;
    /// @notice All USDC pushed on this chain so far.
    uint256 public moved;

    /// @param trip on Elysium the bridge's number of the withdrawal, 0 on HyperEVM
    event Moved(uint256 amount, uint256 trip);

    error WrongChain();
    error BadAccount();
    error TooLittle();
    error NoAccountYet();
    error NotMoved();

    constructor(address account_) {
        if (block.chainid != ELYSIUM && block.chainid != HYPER_EVM) revert WrongChain();
        // the ones Circle's contract refuses: money for them could never leave
        if (account_ == address(0) || account_ == address(CIRCLE) || account_ == USDC_SYSTEM) revert BadAccount();
        account = account_;
    }

    /// @notice Sends everything one step on.
    function push() external returns (uint256 amount) {
        if (block.chainid == ELYSIUM) {
            amount = ELYSIUM_USDC.balanceOf(address(this));
            if (amount < MIN_TRIP) revert TooLittle();
            moved += amount;
            bytes memory trip = ROUTER.outboundTransfer(address(USDC), address(this), amount, 0, 0, "");
            if (ELYSIUM_USDC.balanceOf(address(this)) != 0) revert NotMoved();
            emit Moved(amount, abi.decode(trip, (uint256)));
        } else if (block.chainid == HYPER_EVM) {
            amount = USDC.balanceOf(address(this));
            if (amount == 0) revert TooLittle();
            // Circle takes a deposit for an account that does not exist, and then nobody is credited (seen on the testnet).
            if (!_exists(account)) revert NoAccountYet();
            moved += amount;
            USDC.approve(address(CIRCLE), amount);
            CIRCLE.depositFor(account, amount, PERPS);
            if (USDC.balanceOf(address(this)) != 0) revert NotMoved();
            emit Moved(amount, 0);
        } else {
            revert WrongChain();
        }
    }

    function _exists(address who) internal view returns (bool) {
        (bool ok, bytes memory out) = USER_EXISTS.staticcall{gas: 100_000}(abi.encode(who));
        return ok && out.length == 32 && abi.decode(out, (bool));
    }
}
