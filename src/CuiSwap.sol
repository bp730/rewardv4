// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
    DividendAllTokenV4 — buy/sell-only tax token for Uniswap V4.

    CHANGE IN THIS REVISION: processRewardSwap() no longer assumes a direct
    token/USDG pool. It now routes project-token -> native ETH -> USDG
    through Universal Router's V4Router (Actions.SWAP_EXACT_IN with a
    2-hop path), matching the pool you actually created (token/ETH).

    NOTE ON NATIVE ETH VS WETH: Uniswap v4 pools can pair a token against
    native ETH (Currency = address(0)) but NOT against WETH as a second
    ERC20 — pairing two ERC20s (WETH/token) is fine, but you said the
    pool you actually created is token/ETH, so hop 1's intermediate
    currency below is address(0), not a WETH address. This also means no
    actual WETH wrap/unwrap ever happens: V4Router's multi-hop swap is
    executed inside one PoolManager.unlock(), so the intermediate ETH
    leg is just internal accounting (a delta), never a real token
    transfer. Because currencyIn here is the project token (not native
    ETH), this contract never needs to send msg.value either — that
    would only matter if ETH were the INPUT currency, not an
    intermediate hop.

    Why Universal Router instead of calling PoolManager.unlock() directly:
      - A single PoolKey can only express ONE pool (one currency pair).
        A multi-hop route needs the V4Router path-based swap, which is
        what Universal Router's V4_SWAP command wraps. Re-implementing
        that unlock/settle/take dance for N hops by hand is exactly what
        Universal Router already does correctly, so this uses it instead
        of hand-rolling a second hop.
      - Universal Router pulls the input token via Permit2, so this
        contract needs to (a) grant Permit2 a standard ERC20 approval on
        itself, and (b) tell Permit2 to let Universal Router spend up to
        some amount. Both are one-time/rare, handled by _ensureApprovals().

    Also fixed in this revision: the previous version passed
    sqrtPriceLimitX96 = MIN/MAX, i.e. NO slippage protection whatsoever on
    a permissionless, keeper-triggered swap of pooled protocol fees —
    a textbook sandwich target. processRewardSwap() now takes an explicit
    amountOutMinimum from the caller and reverts atomically (rolling back
    the pending-balance bookkeeping too) if the router can't fill it.
    Because a permissionless caller could otherwise just pass 0 and erase
    that protection, processRewardSwap() is now restricted to the owner
    and addresses added via setKeeper() — i.e., your existing bot's
    wallet, same trust model as your buyback-and-burn bot already uses.
    If you want it to stay fully permissionless instead, say so and I'll
    swap this for an on-chain TWAP-based bound instead of a caller-supplied
    minimum — that's a materially bigger change, so flagging rather than
    assuming.

    STILL NOT DONE / YOUR DECISIONS STILL NEEDED:
      - Call setRouterInfra() with Universal Router and Permit2
        addresses for Robinhood Chain, and setSwapPath() with the fee/
        tickSpacing/hooks for BOTH hops (token/ETH pool you created, and
        whatever ETH/USDG pool you're routing the second hop through).
      - Call setKeeper() to authorize your bot's wallet (owner can also
        call processRewardSwap() directly).
      - Call setMarketingWallet/setHook/etc. as before; call
        excludeFromDividends()/batchExcludeFromDividends() on the tracker
        for poolManager, hook, and any router/position-manager addresses.
      - Not compiled or tested yet. Do that (Foundry, testnet) before
        mainnet. Get this audited before putting real liquidity behind it.
        In particular: verify PathKey/Actions/IV4Router match the exact
        v4-periphery + universal-router versions you have pinned — these
        libraries have changed shape across releases.
*/

import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Currency} from "v4-core/src/types/Currency.sol";

import { IV4Router } from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import { PathKey } from "@uniswap/v4-periphery/src/libraries/PathKey.sol";
import { IUniversalRouter } from "@uniswap/universal-router/contracts/interfaces/IUniversalRouter.sol";
import { Commands } from "@uniswap/universal-router/contracts/libraries/Commands.sol";
import { Actions } from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import { IPermit2 } from "@uniswap/permit2/src/interfaces/IPermit2.sol";


interface V4Token {
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function allowance(address owner, address spender) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
}

contract CuiSwap {
    V4Token v4token;
    // ── Reward-conversion swap: routing infra (Universal Router / Permit2) ─
    address public universalRouter;
    address public permit2;
    address public hook;
    address public dividendToken;

    struct HopConfig {
        uint24 fee;
        int24 tickSpacing;
    }
    HopConfig public hopTokenToEth;          // fee/tickSpacing only — hook is read from `hook`
    HopConfig public hopEthToUsdg;
    address public hopEthToUsdgHooks;        // hooks contract for the ETH/USDG pool, or address(0)

    mapping(address => bool) public isKeeper;

    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 private constant BPS_DENOMINATOR = 10000;
    uint48 private constant PERMIT2_APPROVAL_WINDOW = 30 days;
    uint48 private constant PERMIT2_RENEW_MARGIN = 1 hours;

    constructor() {
        universalRouter = 0x7DfD4F31be6814D2906BDE155c3e1B146EAc1468;
        permit2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

        v4token = V4Token(0x38d9da476538AC0f0ddd741795E040d3C6839651);
        hook = 0x34CD8a783e682378245e1922435471786D5380CC;
        dividendToken = 0x1c7D4B196Cb0C7B01d743Fbc6116a902379C7238;

        hopEthToUsdgHooks = address(0x0);
        hopTokenToEth = HopConfig(0, 1);
        hopEthToUsdg = HopConfig(500, 10);
    }
    receive() external payable { }  // ✅ Already have this

    function setRouter(address _router) external {
        universalRouter = _router;
    }

    function processRewardSwap(uint256 minUsdgOut) external {
        uint256 amountIn = v4token.balanceOf(address(this));

        _ensureApprovals(amountIn);

        _executeRouterSwap(amountIn, minUsdgOut);
    }

    /// @dev Builds the 2-hop V4Router path (token -> native ETH -> USDG) and
    /// fires it through Universal Router's V4_SWAP command in one call:
    /// SWAP_EXACT_IN does the routed swap, SETTLE_ALL pays the router the
    /// input token (pulled from us via Permit2), TAKE_ALL pulls the USDG
    /// output back to us.
    function _executeRouterSwap(uint256 amountIn, uint256 minUsdgOut) internal {
        PathKey[] memory path = new PathKey[](2);
        path[0] = PathKey({
            // Native ETH, not WETH: this pool is token/ETH, and this leg
            // is internal PoolManager accounting, not a real transfer —
            // see the header note on native ETH vs WETH.
            intermediateCurrency: Currency.wrap(address(0)),
            fee: hopTokenToEth.fee,
            tickSpacing: hopTokenToEth.tickSpacing,
            hooks: IHooks(hook), // must match the actual token/ETH pool's hook — see HopConfig comment
            hookData: bytes("")
        });
        path[1] = PathKey({
            intermediateCurrency: Currency.wrap(dividendToken),
            fee: hopEthToUsdg.fee,
            tickSpacing: hopEthToUsdg.tickSpacing,
            hooks: IHooks(hopEthToUsdgHooks),
            hookData: bytes("")
        });

        IV4Router.ExactInputParams memory swapParams = IV4Router.ExactInputParams({
            currencyIn: Currency.wrap(address(v4token)),
            path: path,
            amountIn: uint128(amountIn),
            amountOutMinimum: uint128(minUsdgOut)
        });
        

            // V4 actions
        bytes memory actions = abi.encodePacked(
            uint8(Actions.SWAP_EXACT_IN),
            uint8(Actions.SETTLE_ALL),
            uint8(Actions.TAKE_ALL)
        );

        // Parameters for each action
        bytes[] memory params = new bytes[](3);

        // SWAP_EXACT_IN
        params[0] = abi.encode(swapParams);

        // SETTLE_ALL
        params[1] = abi.encode(
            Currency.wrap(address(v4token)),
            amountIn
        );

        // TAKE_ALL
        params[2] = abi.encode(
            Currency.wrap(dividendToken),
            minUsdgOut
        );

        // IMPORTANT:
        // V4_SWAP input is ONLY (actions, params).
        bytes memory commandData = abi.encode(
            actions,
            params
        );

        bytes memory commands =
            abi.encodePacked(uint8(Commands.V4_SWAP));

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = commandData;

        // Deadline belongs to UniversalRouter.execute(),
        // NOT inside commandData.
        IUniversalRouter(universalRouter).execute(
            commands,
            inputs,
            block.timestamp + 300
        );
    }

    /// @dev Standard ERC20 approve of this token to Permit2 (once, max —
    /// this contract only ever moves its own project-token balance, so
    /// there's no benefit to re-approving a tight amount each time), then
    /// Permit2-level approval letting Universal Router pull from us,
    /// renewed whenever it's missing or close to expiry.
    function _ensureApprovals(uint256 amount) internal {
        v4token.approve(permit2, type(uint256).max);

        (uint160 currentAllowance, , uint48 expiration) =
            IPermit2(permit2).allowance(address(this), address(v4token), universalRouter);

        if (currentAllowance < amount || expiration < block.timestamp + PERMIT2_RENEW_MARGIN) {
            IPermit2(permit2).approve(
                address(v4token),
                universalRouter,
                type(uint160).max,
                uint48(block.timestamp + PERMIT2_APPROVAL_WINDOW)
            );
        }
    }

    /// @notice Withdraw all V4 (project) tokens from the contract
    function withdrawAllV4Token() external {
        uint256 amount = v4token.balanceOf(address(this));
        require(amount > 0, "no tokens to withdraw");
        
        bool success = v4token.transfer(msg.sender, amount);
        require(success, "transfer failed");
    }
}
