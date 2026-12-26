// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ILane} from "../src/LongBox.sol";

/// Stand-ins for Elysium's system contracts, put at their addresses with vm.etch (or anvil_setCode).
/// They only do what the box relies on. The real ones were checked with eth_call on the testnet, see the README.
contract MockRegistry {
    mapping(address => uint256) public linkOf;

    function setLink(uint256 link) external {
        linkOf[msg.sender] = link;
    }

    function callbackCollector() external pure returns (address) {
        return address(0xC0);
    }

    function callbackCostOf(bytes calldata payload, uint64 gasLimit, uint64 price) external pure returns (uint256) {
        return (uint256(gasLimit) + payload.length) * price;
    }

    function minCallbackGasPrice() external pure returns (uint256) {
        return 1e8;
    }
}

contract MockLane {
    event Sent(address indexed from, bytes payload);

    uint256 public count;
    bytes public last;
    uint256 public value;
    ILane.Options public options;
    bool public down;

    error LinkNotSet(address who);

    function setDown(bool d) external {
        down = d;
    }

    function emitIntent(bytes calldata payload) public returns (bytes32) {
        require(!down, "lane down");
        if (MockRegistry(address(0x3335)).linkOf(msg.sender) == 0) revert LinkNotSet(msg.sender);
        last = payload;
        count++;
        emit Sent(msg.sender, payload);
        return keccak256(abi.encode(msg.sender, count));
    }

    function emitIntentWithOptions(bytes calldata payload, ILane.Options calldata o)
        external
        payable
        returns (bytes32)
    {
        value = msg.value;
        options = o;
        return emitIntent(payload);
    }
}

contract MockCore {
    error NotLive();

    uint64 public timeMs;
    bool public stale;

    function set(uint64 timeMs_, bool stale_) external {
        (timeMs, stale) = (timeMs_, stale_);
    }

    function requireLive(uint64) external view returns (uint64, uint64) {
        if (stale) revert NotLive();
        return (1, timeMs);
    }
}

/// Answers any input with the stored bytes, like a read precompile, and refuses every other input.
contract MockRead {
    bytes internal answer;
    bytes internal expected;

    function set(bytes calldata expected_, bytes calldata answer_) external {
        (expected, answer) = (expected_, answer_);
    }

    fallback(bytes calldata input) external returns (bytes memory) {
        require(keccak256(input) == keccak256(expected), "unknown read");
        return answer;
    }
}
