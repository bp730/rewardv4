// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {BaseScript} from "./base/BaseScript.sol";

import {DividendAllTokenV4} from "../src/DividendAllTokenV4.sol";

/// @notice Mines the address and deploys the DividendAllTokenV4.sol Hook contract
contract DeployTokenScript is BaseScript {
    function run() public {
        address deployer = getDeployer();

        // Deploy mock USDG & mock WETH & and pair it
        address usdg = 0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238;
        console.log("usdg address:", usdg);
        console.log("deployer address:", deployer);
        
        string memory name = "MyTestTokenV3";
        string memory symbol = "MTTv3";
        uint8 decimals = 18;
        uint256 totalSupply = 1_000_000_000;
        address receiveAddress = deployer;
        address marketingWallet = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;
        address dividendToken = usdg;     // USDG
        // address poolManager = ;
        uint256 minHoldingForDividend = 1000000;
        uint256 autoProcessGasLimit = 100_000_000;
        uint256 swapProcessGasLimit = 100_000_000;

        DividendAllTokenV4.CreateParams memory params = DividendAllTokenV4.CreateParams({
            name: name,
            symbol: symbol,
            decimals: decimals,
            totalSupply: totalSupply,
            receiveAddress: receiveAddress,
            marketingWallet: marketingWallet,
            dividendToken: dividendToken,
            poolManager: address(poolManager),
            minHoldingForDividend: minHoldingForDividend,
            autoProcessGasLimit: autoProcessGasLimit,
            swapProcessGasLimit: swapProcessGasLimit
        });

        // deploy
        vm.startBroadcast();
        DividendAllTokenV4 v4token = new DividendAllTokenV4(params);
        v4token.enableTrading();
        vm.stopBroadcast();

        console.log("Dividend Tracker address:", address(v4token.dividendTracker()));
        console.log("Dividend TokenV4 address:", address(v4token));
        console.log("poolManager address:", address(poolManager));
    }
}
