// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";

import {BaseScript} from "./base/BaseScript.sol";

import {DividendAllTokenV4} from "../src/DividendAllTokenV4.sol";
import {CuiSwap} from "../src/CuiSwap.sol";
import {DividendAllHook} from "../src/DividendAllHook.sol";

/// @notice Mines the address and deploys the DividendAllTokenV4.sol Hook contract
contract ProcessReward is BaseScript {

    function run() public {
        // deploy
        vm.startBroadcast();

        // DividendAllTokenV4(address(token1)).setSwapPath(
        //     0, 1, 10000, 200, 0x0000000000000000000000000000000000000000    
        // );

        // DividendAllHook(address(0x34CD8a783e682378245e1922435471786D5380CC)).setTaxBps(0, 0, 0, 0);
        // CuiSwap(address(0xDC957879B1676BC2F5bb504dD8006864750b3E0E)).processRewardSwap(1);
        // CuiSwap(payable(0xDC957879B1676BC2F5bb504dD8006864750b3E0E)).withdrawAllV4Token();
        // CuiSwap(payable(0xDC957879B1676BC2F5bb504dD8006864750b3E0E)).setRouter(0x3A9D48AB9751398BbFa63ad67599Bb04e4BdF98b);
        (bool success, ) = address(0xDC957879B1676BC2F5bb504dD8006864750b3E0E).call(
            abi.encodeCall(CuiSwap.processRewardSwap, (1))
        );
        require(success, "call failed");

        // DividendAllTokenV4(address(token1)).processDividends(1_000_000);
        // DividendAllTokenV4(address(token1)).processRewardSwap(1);

        // address marketingWallet = 0x70997970C51812dc3A010C7d01b50e0d17dc79C8;
        // uint256 marketingWalletBalance = 2 * 1_000_000_000 / 100 * (10 ** 18);
        // DividendAllTokenV4(token).transfer(marketingWallet, marketingWalletBalance);

        vm.stopBroadcast();
    }
}
