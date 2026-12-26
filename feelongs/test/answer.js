import { encodePacked, keccak256 } from "viem";
export const TAG = "0x2a1368862e617d382322c79e0f7c94968164f35d2de33208a35cc4480aa17a4e";
export const hashOf = (box, a) => keccak256(encodePacked(["bytes32", "uint256", "address", "bytes32", "uint8", "uint64", "uint128"], [TAG, 99801n, box, a.intent, a.status, a.height, a.filled]));
