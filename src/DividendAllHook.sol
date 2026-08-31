// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
    DividendAllHook — buy/sell-only tax on the project token, split into
    marketing + reward, delivered to the token contract in-kind (project
    token), which later converts it to USDG on its own schedule.

    Fix vs. the earlier draft (see NOTES.md for the full explanation):
      - Added a check against `token.inSwap()` at the top of both
        _beforeSwap and _afterSwap. When the token contract is running its
        own reward-conversion swap (processRewardSwap()), it flips this
        flag on before calling PoolManager and off after. The hook sees the
        flag set and skips taxation entirely for that specific swap.
        Without this, the conversion swap would (a) get taxed by itself,
        leaking part of every conversion back into "pending", and more
        importantly (b) if you ever tried to trigger the conversion
        *synchronously* from within this hook's own callback, PoolManager's
        unlock() would revert on the nested call — V4 does not support
        reentrant unlock(). That's exactly why the conversion swap must be
        triggered as its own separate top-level transaction (see
        DividendAllTokenV4.processRewardSwap()), never called from here.

    STILL A SKELETON:
      - Imports assume v4-core / v4-periphery are installed via forge; pin
        exact versions matching what's deployed on Robinhood Chain and fix
        import paths accordingly.
      - Only handles exact-input swaps cleanly. Exact-output needs separate
        handling if you want to support it.
      - Hook address must be mined via HookMiner for CREATE2 deployment so
        its address encodes the permission flags from getHookPermissions().
      - Not compiled or tested yet. Do that (Foundry, testnet) before mainnet.
      - Get this audited before putting real liquidity behind it.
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

/// @dev Read-only status the hook checks before taxing any swap.
interface IDividendAllTokenSwapStatus {
    function inSwap() external view returns (bool);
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

    uint256 public buyMarketingBps;
    uint256 public buyRewardBps;
    uint256 public sellMarketingBps;
    uint256 public sellRewardBps;

    uint256 public constant BPS_DENOMINATOR = 10000;
    uint256 public constant MAX_TAX_BPS = 2500; // 25% per side, sanity cap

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
        if (params.amountSpecified >= 0) {
            revert ExactOutputNotAllowed();
        }

        // Bypass entirely while the token contract is running its own
        // reward-conversion swap through this same pool.
        if (IDividendAllTokenSwapStatus(token).inSwap()) {
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        bool tokenIsCurrency0 = Currency.unwrap(key.currency0) == token;
        bool tokenIsCurrency1 = Currency.unwrap(key.currency1) == token;
        if (!tokenIsCurrency0 && !tokenIsCurrency1) {
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
        }

        bool tokenIsInput = (params.zeroForOne && tokenIsCurrency0) || (!params.zeroForOne && tokenIsCurrency1);
        if (!tokenIsInput) {
            // Buy case — handled in _afterSwap instead.
            return (BaseHook.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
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
        if (IDividendAllTokenSwapStatus(token).inSwap()) {
            return (BaseHook.afterSwap.selector, 0);
        }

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

        bool outputIsToken0 = params.zeroForOne ? false : true;
        int256 outputAmount = outputIsToken0 ? delta.amount0() : delta.amount1();
        if (outputAmount <= 0) {
            return (BaseHook.afterSwap.selector, 0);
        }

        uint256 amountOut = uint256(outputAmount);
        uint256 totalTax = amountOut * totalBps / BPS_DENOMINATOR;
        require(totalTax <= ((uint256(1) << 127) - 1), "fee too large");
        if (totalTax == 0) return (BaseHook.afterSwap.selector, 0);

        uint256 marketingAmount = amountOut * buyMarketingBps / BPS_DENOMINATOR;
        uint256 rewardAmount = totalTax - marketingAmount;

        Currency outputCurrency = tokenIsCurrency0 ? key.currency0 : key.currency1;
        poolManager.take(outputCurrency, address(this), totalTax);

        IApprove(token).approve(token, totalTax);
        IDividendAllTokenHookCallback(token).onSwapFeeCollected(false, marketingAmount, rewardAmount);

        return (BaseHook.afterSwap.selector, int128(int256(totalTax)));
    }
}
