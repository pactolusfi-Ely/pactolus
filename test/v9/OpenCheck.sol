// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// A price check that agrees with everything, for the tests of all the rest (the real one: CheckV9.t.sol, LaunchV9Fork.t.sol).
contract OpenCheck {
    function check(uint160) external pure returns (uint160) { return 0; }
    function checkFor(address, uint160) external pure returns (uint160) { return 0; }
}
