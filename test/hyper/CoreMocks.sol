// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Vm} from "forge-std/Vm.sol";
import {ICoreClock} from "../../src/PactolusHyperPrice.sol";

/// Stand-in for 0xE15: a snapshot `age` ms old.
contract MockClock {
    error NotLive(uint8 status, uint64 coreAgeMs);
    uint8 public status; uint64 public age; int64 public ahead; // ahead: a clock that is wrong without saying so
    function set(uint8 s, uint64 a, int64 x) external { (status, age, ahead) = (s, a, x); }
    function requireLive(uint64 max) external view returns (uint64, uint64) {
        if (status != 0 || age > max) revert NotLive(status, age);
        return (1, uint64(int64(uint64(block.timestamp * 1000)) - int64(age) + ahead));
    }
}

/// Stand-in for a price read: plain argument in, one word out, about the gas of the real one, and an error when the read
/// was not declared. The real rule about access lists is tried on the testnet itself: hyper/probe.mjs.
contract MockRead {
    error EL1ReadUnavailable(uint8 reason);
    enum Mode { Ok, Undeclared, Empty, Short, Long, Burn, Fail }
    mapping(uint256 => uint256) internal _price; Mode public mode;
    function setPrice(uint256 perp, uint256 p) external { _price[perp] = p; }
    function setMode(Mode m) external { mode = m; }
    fallback() external {
        require(msg.data.length == 32, "plain argument");
        uint256 p = _price[abi.decode(msg.data, (uint256))];
        uint256 g = gasleft();
        while (g - gasleft() < 600) {}
        Mode m = mode;
        if (m == Mode.Undeclared) revert EL1ReadUnavailable(2);
        if (m == Mode.Empty) return;
        if (m == Mode.Burn) assembly { invalid() }
        if (m == Mode.Fail) assembly { mstore(0, p) revert(0, 32) } // looks like an answer
        uint256 n = m == Mode.Short ? 31 : m == Mode.Long ? 64 : 32;
        assembly { mstore(0, p) return(0, n) }
    }
}

library Core {
    Vm constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    MockClock constant CLOCK = MockClock(address(0xE15));
    MockRead constant MARK = MockRead(address(0x806));
    MockRead constant ORACLE = MockRead(address(0x807));

    function install() internal {
        vm.etch(address(CLOCK), type(MockClock).runtimeCode);
        vm.etch(address(MARK), type(MockRead).runtimeCode);
        vm.etch(address(ORACLE), type(MockRead).runtimeCode);
    }
    function price(uint256 perp, uint256 mark, uint256 oracle) internal { MARK.setPrice(perp, mark); ORACLE.setPrice(perp, oracle); }
}
