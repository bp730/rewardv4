// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {BaseScript} from "./base/BaseScript.sol";

import {DividendAllHook} from "../src/DividendAllHook.sol";
import {DividendAllTokenV4} from "../src/DividendAllTokenV4.sol";

/// @notice Mines the address and deploys the DividendAllHook.sol Hook contract
contract DeployHookScript is BaseScript {
    function run() public {
        // hook contracts must have specific flags encoded in the address
        uint160 flags = uint160(
            Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
                | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG
        );

        address token = address(token1);
        uint256 buyMarketingBps = 300;
        uint256 buyRewardBps = 400;
        uint256 sellMarketingBps = 300;
        uint256 sellRewardBps = 400;

        // Mine a salt that will produce a hook address with the correct flags
        bytes memory constructorArgs = abi.encode(
            poolManager,
            token,
            buyMarketingBps,
            buyRewardBps,
            sellMarketingBps,
            sellRewardBps
        );
        (address hookAddress, bytes32 salt) =
            HookMiner.find(CREATE2_FACTORY, flags, type(DividendAllHook).creationCode, constructorArgs);

        // Deploy the hook using CREATE2
        vm.startBroadcast();
        DividendAllHook hook = new DividendAllHook{salt: salt}(
            poolManager,
            token,
            buyMarketingBps,
            buyRewardBps,
            sellMarketingBps,
            sellRewardBps
        );
        // set hook on v4token
        vm.sleep(2000); // 2 second delay
        DividendAllTokenV4(token).setHook(address(hook));
        vm.stopBroadcast();

        console.log("Hook Address", address(hook));
        require(address(hook) == hookAddress, "DeployHookScript: Hook Address Mismatch");
    }
}
