// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {BaseScript} from "./base/BaseScript.sol";

contract SwapScript is BaseScript {
    function run() external {
        bool buyTokensWithETH = false; // Set to true to buy tokens

        address deployer = getDeployer();

        PoolKey memory poolKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: 0, // 3000
            tickSpacing: 1,
            hooks: hookContract // This must match the pool
        });
        bytes memory hookData = new bytes(0);

        vm.startBroadcast();

        // We'll approve both, just for testing.
        if (!Currency.wrap(address(token1)).isAddressZero())
            token1.approve(address(swapRouter), type(uint256).max);

        if (!Currency.wrap(address(token0)).isAddressZero())
            token0.approve(address(swapRouter), type(uint256).max);

        if (buyTokensWithETH) {
            int256 ethAmount = 1e16;
            // function swap(
            //     int256 amountSpecified,
            //     uint256 amountLimit,
            //     bool zeroForOne,
            //     PoolKey calldata poolKey,
            //     bytes calldata hookData,
            //     address receiver,
            //     uint256 deadline
            // ) 

            // Execute swap
            swapRouter.swap{value: uint256(ethAmount)}(
                -ethAmount,
                1, // Very bad, but we want to allow for unlimited price impact
                true,
                poolKey,
                hookData,
                deployer,
                block.timestamp + 300
            );
        } else {
            int256 amountIn = -1000000e18;
            // Execute swap
            swapRouter.swap(
                amountIn,
                1, // Very bad, but we want to allow for unlimited price impact
                false,
                poolKey,
                hookData,
                deployer,
                block.timestamp + 300
            );
        }

        vm.stopBroadcast();
    }
}
