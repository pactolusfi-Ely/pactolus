// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @dev Ramses V3 core pool: a Uniswap v3 fork whose positions carry an extra `index`
///      (position key = keccak256(abi.encodePacked(owner, index, tickLower, tickUpper))).
interface IRamsesV3Pool {
    function factory() external view returns (address);
    function token0() external view returns (address);
    function token1() external view returns (address);
    function tickSpacing() external view returns (int24);
    /// @dev current swap fee in 1e-6; Ramses changes it at any time
    function fee() external view returns (uint24);
    function slot0() external view returns (
        uint160 sqrtPriceX96, int24 tick, uint16 observationIndex, uint16 observationCardinality,
        uint16 observationCardinalityNext, uint24 feeProtocol, bool unlocked
    );
    function observe(uint32[] calldata secondsAgos) external view returns (int56[] memory tickCumulatives, uint160[] memory);
    function positions(bytes32 key) external view returns (
        uint128 liquidity, uint256 feeGrowthInside0LastX128, uint256 feeGrowthInside1LastX128, uint128 tokensOwed0, uint128 tokensOwed1
    );
    function mint(address recipient, uint256 index, int24 tickLower, int24 tickUpper, uint128 amount, bytes calldata data)
        external returns (uint256 amount0, uint256 amount1);
    function burn(uint256 index, int24 tickLower, int24 tickUpper, uint128 amount) external returns (uint256 amount0, uint256 amount1);
    function collect(address recipient, uint256 index, int24 tickLower, int24 tickUpper, uint128 amount0Requested, uint128 amount1Requested)
        external returns (uint128 amount0, uint128 amount1);
    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96, bytes calldata data)
        external returns (int256 amount0, int256 amount1);
}

interface IRamsesV3Factory {
    function getPool(address tokenA, address tokenB, int24 tickSpacing) external view returns (address);
}

/// @dev Claim for a position held directly in the pool. The caller must be the position's owner AND on the gauge's
///      list of authorised claimers (granted by Ramses).
interface IRamsesGauge {
    function pool() external view returns (address);
    function getReward(address owner, uint256 index, int24 tickLower, int24 tickUpper, address[] memory tokens, address receiver) external;
}

interface IWrappedNative {
    function deposit() external payable;
    function withdraw(uint256) external;
}
