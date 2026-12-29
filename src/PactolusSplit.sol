// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "./interfaces/IUniswapV3.sol";

interface ICreatorFees {
    function claimCreatorFees() external returns (uint256, uint256);
}

/// @title PactolusSplit
/// @notice Two-way splitter used as a vault's `creator` when a launchpad partner brought the vault:
///         the project gets (10_000 - partnerBps) of the creator fees, the partner gets partnerBps. The split is fixed.
///         Each payee has an account of its own for each token: `releaseTo` pays one of them, whatever the other one does,
///         and what a payee cannot receive waits for it alone. Anyone may call it; the money goes to the payee, or to the
///         receiver that payee chose for itself. `claim` and `release` pay both at once, each if it can be paid.
/// @dev Tokens that take a fee on transfer or change balances are not supported, as in the vaults. Rewards that a token pays
///      its holders only when they ask for them are not collected here.
contract PactolusSplit {
    address public immutable project;
    address public immutable partner;
    uint16 public immutable partnerBps;

    mapping(address => mapping(bool => uint256)) public released; // token => to the partner? => paid out so far
    mapping(address => address) public receiverOf;                // payee => where its part goes; 0 = to the payee

    event Released(address indexed token, bool indexed toPartner, address to, uint256 amount);
    event ReceiverSet(address indexed payee, address receiver);

    error BadConfig();
    error NotPayee();
    error TransferFailed();

    constructor(address _project, address _partner, uint16 _partnerBps) {
        // paying itself would count the same money twice
        if (_project == address(0) || _partner == address(0) || _project == address(this) || _partner == address(this)
            || _partnerBps > 10_000) revert BadConfig();
        (project, partner, partnerBps) = (_project, _partner, _partnerBps);
    }

    receive() external payable {}

    /// @notice A payee names another receiver for its own part, also of what is waiting (0 = back to itself).
    function setReceiver(address to) external {
        if (msg.sender != project && msg.sender != partner) revert NotPayee();
        if (to == address(this)) revert BadConfig();
        receiverOf[msg.sender] = to;
        emit ReceiverSet(msg.sender, to);
    }

    /// @notice Pull the creator fees from a vault and pay both payees. `token0`/`token1` are the vault's currencies
    ///         (address(0) = native HYPE).
    function claim(address vault, address token0, address token1) external {
        ICreatorFees(vault).claimCreatorFees();
        release(token0);
        release(token1);
    }

    /// @notice Pay both payees what is due to them in `token` (address(0) = native HYPE). What one of them cannot receive
    ///         stays due to it (`due`). A payee that burns the gas it is given can make this fail: use `releaseTo` then.
    function release(address token) public {
        try this.releaseTo(token, true) {} catch {}
        try this.releaseTo(token, false) {} catch {}
    }

    /// @notice Pay one payee, the partner or the project, what is due to it in `token`, or revert.
    function releaseTo(address token, bool toPartner) public {
        uint256 v = due(token, toPartner);
        if (v == 0) return;
        released[token][toPartner] += v;
        address payee = toPartner ? partner : project;
        address to = receiverOf[payee];
        if (to == address(0)) to = payee;
        _send(token, to, v);
        emit Released(token, toPartner, to, v);
    }

    /// @notice A payee's part of everything that ever came in, less what it was paid.
    function due(address token, bool toPartner) public view returns (uint256) {
        uint256 all = (token == address(0) ? address(this).balance : IERC20(token).balanceOf(address(this)))
            + released[token][true] + released[token][false];
        uint256 part = all * partnerBps / 10_000;
        if (!toPartner) part = all - part;
        uint256 paid = released[token][toPartner];
        return part > paid ? part - paid : 0;
    }

    function _send(address t, address to, uint256 v) internal {
        bool ok;
        bytes memory r;
        if (t == address(0)) {
            (ok,) = to.call{value: v}("");
        } else {
            (ok, r) = t.call(abi.encodeCall(IERC20.transfer, (to, v)));
        }
        if (!ok || (r.length != 0 && !abi.decode(r, (bool)))) revert TransferFailed();
    }
}
