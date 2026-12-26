// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Token} from "./FeeRoad.t.sol";

/// For test/road.test.js. The bridge in small: what leaves Elysium becomes a numbered message, and the outbox pays each once.
contract ArbSys {
    event L2ToL1Tx(
        address caller,
        address indexed destination,
        uint256 indexed hash,
        uint256 indexed position,
        uint256 arbBlockNum,
        uint256 ethBlockNum,
        uint256 timestamp,
        uint256 callvalue,
        bytes data
    );
    uint256 public sent;

    function sendTxToL1(address to, bytes calldata data) external returns (uint256 n) {
        n = sent++;
        emit L2ToL1Tx(msg.sender, to, uint256(keccak256(data)), n, block.number, 1, block.timestamp, 0, data);
    }
}

contract BridgeRouter {
    function outboundTransfer(address token, address to, uint256 n, uint256, uint256, bytes calldata)
        external
        payable
        returns (bytes memory)
    {
        Token(0x7D29d8047B905000459c0E80c34a26CeedcB47b2).burn(msg.sender, n);
        bytes memory data = abi.encodeWithSignature(
            "finalizeInboundTransfer(address,address,address,uint256,bytes)", token, msg.sender, to, n, ""
        );
        return abi.encode(ArbSys(address(100)).sendTxToL1(0x792487eF5E423104bec94e8c58E814e5E0450cEA, data));
    }
}

contract Node {
    function constructOutboxProof(uint64 size, uint64) external pure returns (bytes32, bytes32, bytes32[] memory proof) {
        return (0, keccak256(abi.encode(size)), proof);
    }
}

contract Outbox {
    mapping(uint256 => bool) public isSpent;

    function executeTransaction(
        bytes32[] calldata,
        uint256 index,
        address,
        address,
        uint256,
        uint256,
        uint256,
        uint256,
        bytes calldata data
    ) external {
        require(!isSpent[index], "ALREADY_SPENT");
        isSpent[index] = true;
        (address token,, address to, uint256 n,) = abi.decode(data[4:], (address, address, address, uint256, bytes));
        Token(token).mint(to, n);
    }
}
