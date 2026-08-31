// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {BaseScript} from "./base/BaseScript.sol";

import {CuiSwap} from "../src/CuiSwap.sol";

contract DeployCuiSwapScript is BaseScript {
    function run() public {

        // deploy
        vm.startBroadcast();
        CuiSwap cuiswap = new CuiSwap();
        vm.stopBroadcast();
// 0x7B07f86345dc36B476077870Baf12E94592359Ba
        console.log("cuiswap address:", address(cuiswap));
    }
}
