// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
    DividendAllHook — buy/sell-only tax, split into marketing + reward.

    Simplified vs. the earlier draft:
      - No beforeAddLiquidity/beforeRemoveLiquidity logic needed (no LP tax
        bucket exists anymore) — those permission bits are now false.
      - Skims total tax (marketing + reward bps) and reports the SPLIT
        amounts to the token so it doesn't have to re-derive the split.
      - Handles BOTH directions: sell tax taken in beforeSwap (token is the
        input, amount is known up front), buy tax taken in afterSwap (token
        is the output, amount is only known after the swap executes).

    STILL A SKELETON:
      - Imports assume v4-core / v4-periphery are installed via forge; pin
        exact versions matching what's deployed on Robinhood Chain and fix
        import paths accordingly.
      - Only handles exact-input swaps cleanly. Exact-output needs separate
        handling if you want to support it — see the TODOs below.
      - Hook address must be mined via HookMiner for CREATE2 deployment so its
        address encodes the permission flags returned by getHookPermissions().
      - Not compiled or tested yet. Do that (Foundry, testnet) before mainnet.
*/

import {BaseHook} from "v4-periphery/src/utils/BaseHook.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "v4-core/src/types/BeforeSwapDelta.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";

interface IDividendAllTokenHookCallback {
    function onSwapFeeCollected(bool isSell, uint256 marketingAmount, uint256 rewardAmount) external;
}

interface IApprove {
    function approve(address spender, uint256 amount) external returns (bool);
}

error ZeroAddress();
error TaxTooHigh();
error ExactOutputNotAllowed();

contract DividendAllHook is BaseHook {
    using CurrencyLibrary for Currency;

    address public immutable token;
    address public owner;

    // Buy/Sell Fee
    uint256 public buyMarketingBps;
    uint256 public buyRewardBps;
    uint256 public sellMarketingBps;
    uint256 public sellRewardBps;

    uint256 public constant BPS_DENOMINATOR = 10000;
    uint256 public constant MAX_TAX_BPS = 2500; // 25%

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    constructor(
        IPoolManager _poolManager,
        address _token,
        uint256 _buyMarketingBps,
        uint256 _buyRewardBps,
        uint256 _sellMarketingBps,
        uint256 _sellRewardBps
    ) BaseHook(_poolManager) {
        if (_token == address(0)) revert ZeroAddress();
        token = _token;
        owner = msg.sender;
        _setTaxBps(_buyMarketingBps, _buyRewardBps, _sellMarketingBps, _sellRewardBps);
    }

    function setTaxBps(
        uint256 newBuyMarketingBps,
        uint256 newBuyRewardBps,
        uint256 newSellMarketingBps,
        uint256 newSellRewardBps
    ) external onlyOwner {
        _setTaxBps(newBuyMarketingBps, newBuyRewardBps, newSellMarketingBps, newSellRewardBps);
    }

    function _setTaxBps(
        uint256 newBuyMarketingBps,
        uint256 newBuyRewardBps,
        uint256 newSellMarketingBps,
        uint256 newSellRewardBps
    ) internal {
        if (newBuyMarketingBps + newBuyRewardBps > MAX_TAX_BPS) revert TaxTooHigh();
        if (newSellMarketingBps + newSellRewardBps > MAX_TAX_BPS) revert TaxTooHigh();
        buyMarketingBps = newBuyMarketingBps;
        buyRewardBps = newBuyRewardBps;
        sellMarketingBps = newSellMarketingBps;
        sellRewardBps = newSellRewardBps;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @dev SELL case: `token` is the swap's input currency, so the amount
    /// being given up is known before the swap runs. Skim tax here.
    function _beforeSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata
    ) internal override returns (bytes4, BeforeSwapDelta, uint24) {
        bool tokenIsCurrency0 = Currency.unwrap(key.currency0) == token;
        bool tokenIsCurrency1 = Currency.unwrap(key.currency1) == token;
        if (!tokenIsCurrency0 && !tokenIsCurrency1) {
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        bool tokenIsInput = (params.zeroForOne && tokenIsCurrency0) || (!params.zeroForOne && tokenIsCurrency1);
        if (!tokenIsInput) {
            // This is the buy case — handled in _afterSwap instead.
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }
        if (!params.amountSpecified.isExactInput()) {
            // TODO: exact-output sells need the tax computed differently
            revert ExactOutputNotAllowed();
            
            // (amount isn't known until the swap resolves) — not handled here.
            // return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        uint256 totalBps = sellMarketingBps + sellRewardBps;
        if (totalBps == 0) {
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        uint256 amountIn = uint256(-params.amountSpecified);
        uint256 totalTax = amountIn * totalBps / BPS_DENOMINATOR;
        if (totalTax == 0) {
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        uint256 marketingAmount = amountIn * sellMarketingBps / BPS_DENOMINATOR;
        uint256 rewardAmount = totalTax - marketingAmount;

        Currency inputCurrency = params.zeroForOne ? key.currency0 : key.currency1;
        poolManager.take(inputCurrency, address(this), totalTax);

        IApprove(token).approve(token, totalTax);
        IDividendAllTokenHookCallback(token).onSwapFeeCollected(true, marketingAmount, rewardAmount);

        BeforeSwapDelta delta = toBeforeSwapDelta(int128(int256(totalTax)), 0);
        return (BaseHook.beforeSwap.selector, delta, 0);
    }

    /// @dev BUY case: `token` is the swap's output currency. The amount the
    /// trader receives is only known once the swap has executed, so tax is
    /// taken here on the output leg via the returned delta.
    function _afterSwap(
        address,
        PoolKey calldata key,
        SwapParams calldata params,
        BalanceDelta delta,
        bytes calldata
    ) internal override returns (bytes4, int128) {
        bool tokenIsCurrency0 = Currency.unwrap(key.currency0) == token;
        bool tokenIsCurrency1 = Currency.unwrap(key.currency1) == token;
        if (!tokenIsCurrency0 && !tokenIsCurrency1) {
            return (BaseHook.afterSwap.selector, 0);
        }

        bool tokenIsOutput = (params.zeroForOne && tokenIsCurrency1) || (!params.zeroForOne && tokenIsCurrency0);
        if (!tokenIsOutput) {
            return (BaseHook.afterSwap.selector, 0); // sell case, already handled in beforeSwap
        }

        uint256 totalBps = buyMarketingBps + buyRewardBps;
        if (totalBps == 0) {
            return (BaseHook.afterSwap.selector, 0);
        }

        // Output amount the trader is owed on the `token` leg.
        int128 tokenDelta = tokenIsCurrency0 ? delta.amount0() : delta.amount1();
        if (tokenDelta <= 0) return (BaseHook.afterSwap.selector, 0); // nothing owed to trader on this leg

        uint256 amountOut = uint256(uint128(tokenDelta));
        uint256 totalTax = amountOut * totalBps / BPS_DENOMINATOR;
        if (totalTax == 0) return (BaseHook.afterSwap.selector, 0);

        uint256 marketingAmount = amountOut * buyMarketingBps / BPS_DENOMINATOR;
        uint256 rewardAmount = totalTax - marketingAmount;

        Currency outputCurrency = tokenIsCurrency0 ? key.currency0 : key.currency1;
        poolManager.take(outputCurrency, address(this), totalTax);

        IApprove(token).approve(token, totalTax);
        IDividendAllTokenHookCallback(token).onSwapFeeCollected(false, marketingAmount, rewardAmount);

        // Reduce what the swapper receives by totalTax (positive value = hook keeps it).
        return (BaseHook.afterSwap.selector, int128(int256(totalTax)));
    }
}
