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

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Currency} from "v4-core/src/types/Currency.sol";

import { IV4Router } from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import { PathKey } from "@uniswap/v4-periphery/src/libraries/PathKey.sol";
import { IUniversalRouter } from "@uniswap/universal-router/contracts/interfaces/IUniversalRouter.sol";
import { Commands } from "@uniswap/universal-router/contracts/libraries/Commands.sol";
import { Actions } from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import { IPermit2 } from "@uniswap/permit2/src/interfaces/IPermit2.sol";

import {DividendTracker} from "./DividendTracker.sol";

error ZeroAddress();
error NotOwner();
error Unauthorized();
error InsufficientBalance();
error InsufficientAllowance();
error Blacklisted();
error TradingNotEnabled();
error DecimalsOverflow();
error ZeroSupply();
error InvalidState();
error AlreadySwapping();
error ReentrantCall();
error SwapNotReady();
error RouterNotSet();
error PathNotSet();
error RewardProcessFailed(bytes reason);

interface IERC20 {
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function allowance(address owner, address spender) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
}

abstract contract DividendAllOwnable {
    address private _owner;

    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    constructor() {
        _transferOwnership(msg.sender);
    }

    modifier onlyOwner() {
        if (_owner != msg.sender) revert NotOwner();
        _;
    }

    function owner() public view virtual returns (address) {
        return _owner;
    }

    function transferOwnership(address newOwner) public virtual onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        _transferOwnership(newOwner);
    }

    function renounceOwnership() public virtual onlyOwner {
        _transferOwnership(address(0));
    }

    function _transferOwnership(address newOwner) internal virtual {
        address oldOwner = _owner;
        _owner = newOwner;
        emit OwnershipTransferred(oldOwner, newOwner);
    }
}

contract DividendAllTokenV4 is IERC20, DividendAllOwnable {
    mapping(address => uint256) private _balances;
    mapping(address => mapping(address => uint256)) private _allowances;

    string private _name;
    string private _symbol;
    uint8 private _decimals;
    uint256 private _tTotal;
    uint256 public immutable initialSupply; // snapshot at mint, never changed by burn()

    address public marketingWallet;
    address public dividendToken;      // fixed reward token, e.g. USDG
    address public hook;               // DividendAllHook — only caller of onSwapFeeCollected
    IPoolManager public poolManager;
    DividendTracker public dividendTracker;

    mapping(address => bool) public blacklist;
    bool public blacklistEnabled;
    bool public tradingEnabled;

    // ── Reward-conversion swap: routing infra (Universal Router / Permit2) ─
    address public universalRouter;
    address public permit2;
    // No stored WETH address: hop 1's intermediate currency is native ETH
    // (Currency.wrap(address(0))), hard-coded in _executeRouterSwap().

    // Per-hop pool params.
    //
    // Hop 1 (project token / native ETH) deliberately has NO stored hooks
    // field. That pool's hook IS `hook` (your DividendAllHook) — the same
    // address already tracked via setHook(). Storing a second,
    // separately-set copy here would let it drift out of sync with the
    // real pool (wrong hook address -> PathKey resolves to a different,
    // uninitialized poolId -> revert) or with a future setHook() change.
    // hop1's hook is read live from `hook` at swap time instead; see
    // _executeRouterSwap().
    //
    // Hop 2 (native ETH / USDG) is a separate pool that isn't necessarily
    // tied to your hook, so its hooks address is configured explicitly
    // here (address(0) if that pool has no hook).
    struct HopConfig {
        uint24 fee;
        int24 tickSpacing;
    }
    HopConfig public hopTokenToEth;          // fee/tickSpacing only — hook is read from `hook`
    HopConfig public hopEthToUsdg;
    address public hopEthToUsdgHooks;        // hooks contract for the ETH/USDG pool, or address(0)
    bool public swapPathSet;

    mapping(address => bool) public isKeeper;

    // ── Reward-conversion swap bookkeeping ───────────────────────────────
    uint256 public pendingMarketingTokens;  // project-token units awaiting swap -> USDG
    uint256 public pendingRewardTokens;     // project-token units awaiting swap -> USDG
    uint256 public swapThresholdBps = 25;   // 0.25% of totalSupply must be pending to trigger a swap
    uint256 public maxSwapBps = 25;         // 0.25% of totalSupply max swapped per call
    uint256 public minSwapInterval = 2 minutes;
    uint256 public lastSwapTimestamp;
    bool public swapping;                   // true only during processRewardSwap()'s external call

    uint256 public autoProcessGasLimit;     // used by processDividends()'s own payout pass
    uint256 public swapProcessGasLimit;     // used by onSwapFeeCollected's opportunistic payout pass

    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 private constant BPS_DENOMINATOR = 10000;
    uint48 private constant PERMIT2_APPROVAL_WINDOW = 30 days;
    uint48 private constant PERMIT2_RENEW_MARGIN = 1 hours;

    event RewardSwapAndDistribute(uint256 tokenAmountIn, uint256 usdgReceived, uint256 marketingUsdg, uint256 rewardUsdg);
    event RewardProcessFailedEvent(bytes reason);
    event SwapFeeCollected(bool indexed isSell, uint256 marketingAmount, uint256 rewardAmount);
    event RouterInfraSet(address universalRouter, address permit2);
    event SwapPathSet(uint24 feeTokenEth, int24 tickSpacingTokenEth, uint24 feeEthUsdg, int24 tickSpacingEthUsdg, address hooksEthUsdg);
    event KeeperUpdated(address indexed keeper, bool allowed);
    event TradingEnabled(bool indexed enabled, uint256 timestamp);

    modifier onlyHook() {
        if (msg.sender != hook) revert Unauthorized();
        _;
    }

    // Owner can always call processRewardSwap() directly (e.g. to force a
    // swap or if the keeper bot is down); approved keepers are meant to be
    // your automation wallet, same pattern as your buyback-and-burn bot.
    modifier onlyKeeper() {
        if (msg.sender != owner() && !isKeeper[msg.sender]) revert Unauthorized();
        _;
    }

    // Defense-in-depth reentrancy guard, separate from `swapping` (which
    // has its own distinct meaning: bypass hook tax + trading-enabled
    // check). Applied to any function that ends up calling out to the
    // reward token (USDG) or the router — assumed to be standard
    // contracts with no reentrant transfer hooks, but this guard means
    // that assumption isn't load-bearing for fund safety.
    uint256 private _reentrancyStatus = 1;

    modifier nonReentrant() {
        if (_reentrancyStatus == 2) revert ReentrantCall();
        _reentrancyStatus = 2;
        _;
        _reentrancyStatus = 1;
    }

    struct CreateParams {
        string name;
        string symbol;
        uint8 decimals;
        uint256 totalSupply;
        address receiveAddress;
        address marketingWallet;
        address dividendToken;     // USDG
        address poolManager;
        uint256 minHoldingForDividend;
        uint256 autoProcessGasLimit;
        uint256 swapProcessGasLimit;
    }

    constructor(CreateParams memory params) {
        if (params.decimals > 18) revert DecimalsOverflow();
        if (params.totalSupply == 0) revert ZeroSupply();
        if (params.receiveAddress == address(0)) revert ZeroAddress();
        if (params.marketingWallet == address(0)) revert ZeroAddress();
        if (params.dividendToken == address(0)) revert ZeroAddress();
        if (params.dividendToken == address(this)) revert InvalidState();
        if (params.poolManager == address(0)) revert ZeroAddress();
        if (params.minHoldingForDividend == 0) revert InvalidState();
        if (params.autoProcessGasLimit == 0) revert InvalidState();
        if (params.swapProcessGasLimit == 0) revert InvalidState();

        _name = params.name;
        _symbol = params.symbol;
        _decimals = params.decimals;
        _tTotal = params.totalSupply * 10 ** params.decimals;
        initialSupply = _tTotal;

        marketingWallet = params.marketingWallet;
        dividendToken = params.dividendToken;
        poolManager = IPoolManager(params.poolManager);

        autoProcessGasLimit = params.autoProcessGasLimit;
        swapProcessGasLimit = params.swapProcessGasLimit;

        dividendTracker = new DividendTracker(
            address(this),
            params.receiveAddress,
            params.dividendToken,
            params.poolManager, // PoolManager holds all pooled liquidity in V4 — exclude by default
            address(0),          // fill with hook address after setHook()
            params.minHoldingForDividend
        );

        _balances[params.receiveAddress] = _tTotal;
        emit Transfer(address(0), params.receiveAddress, _tTotal);
        dividendTracker.setBalance(params.receiveAddress, _tTotal);

        _transferOwnership(params.receiveAddress);
    }

    // ── Standard ERC20 ──────────────────────────────────────────────────

    function name() public view returns (string memory) { return _name; }
    function symbol() public view returns (string memory) { return _symbol; }
    function decimals() public view returns (uint8) { return _decimals; }
    function totalSupply() public view override returns (uint256) { return _tTotal - _balances[DEAD]; }
    function balanceOf(address account) public view override returns (uint256) { return _balances[account]; }

    function transfer(address to, uint256 amount) public override returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function allowance(address owner_, address spender) public view override returns (uint256) {
        return _allowances[owner_][spender];
    }

    function approve(address spender, uint256 amount) public override returns (bool) {
        _approve(msg.sender, spender, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        uint256 currentAllowance = _allowances[from][msg.sender];
        if (currentAllowance < amount) revert InsufficientAllowance();
        unchecked { _approve(from, msg.sender, currentAllowance - amount); }
        _transfer(from, to, amount);
        return true;
    }

    function _approve(address owner_, address spender, uint256 amount) internal {
        _allowances[owner_][spender] = amount;
        emit Approval(owner_, spender, amount);
    }

    /// @notice Permanently removes `amount` from the caller's balance and
    /// from total supply.
    function burn(uint256 amount) external {
        address account = msg.sender;
        if (_balances[account] < amount) revert InsufficientBalance();
        unchecked { _balances[account] -= amount; }
        _tTotal -= amount;
        emit Transfer(account, address(0), amount);
        dividendTracker.setBalance(account, _balances[account]);
    }

    /// @dev No tax logic here — buy/sell tax is taken by the hook before
    /// tokens ever reach a plain transfer. `swapping` bypasses the
    /// trading-not-enabled check for the internal approval/transfer this
    /// contract makes while a reward swap is in flight.
    function _transfer(address from, address to, uint256 amount) internal {
        if (from == address(0) || to == address(0)) revert ZeroAddress();
        if (_balances[from] < amount) revert InsufficientBalance();
        if (blacklistEnabled && (blacklist[from] || blacklist[to])) revert Blacklisted();
        if (!tradingEnabled && from != owner() && to != owner() && !swapping) revert TradingNotEnabled();

        unchecked { _balances[from] -= amount; }
        _balances[to] += amount;
        emit Transfer(from, to, amount);

        if (!swapping) {
            dividendTracker.setBalance(from, _balances[from]);
            dividendTracker.setBalance(to, _balances[to]);
        }
    }

    // ── Admin ────────────────────────────────────────────────────────────

    function setHook(address newHook) external onlyOwner {
        if (newHook == address(0)) revert ZeroAddress();
        hook = newHook;
    }

    /// @notice One-time infra wiring for the reward-conversion swap.
    function setRouterInfra(address _universalRouter, address _permit2) external onlyOwner {
        if (_universalRouter == address(0) || _permit2 == address(0)) revert ZeroAddress();
        universalRouter = _universalRouter;
        permit2 = _permit2;
        emit RouterInfraSet(_universalRouter, _permit2);
    }

    /// @notice Configure the two-hop route: project token -> native ETH -> USDG.
    /// Pass fee/tickSpacing exactly as used when each pool was
    /// initialized. hop 1's hook is NOT a parameter here — it's always
    /// read live from `hook` (see comment on HopConfig above), so `hook`
    /// must already be set via setHook() before this is called, and the
    /// token/ETH pool must actually have been initialized with that same
    /// hook address. hooksEthUsdg = address(0) if that pool has no hook.
    function setSwapPath(
        uint24 feeTokenEth,
        int24 tickSpacingTokenEth,
        uint24 feeEthUsdg,
        int24 tickSpacingEthUsdg,
        address hooksEthUsdg
    ) external onlyOwner {
        if (hook == address(0)) revert InvalidState(); // set the hook first — hop 1 depends on it
        hopTokenToEth = HopConfig(feeTokenEth, tickSpacingTokenEth);
        hopEthToUsdg = HopConfig(feeEthUsdg, tickSpacingEthUsdg);
        hopEthToUsdgHooks = hooksEthUsdg;
        swapPathSet = true;
        emit SwapPathSet(feeTokenEth, tickSpacingTokenEth, feeEthUsdg, tickSpacingEthUsdg, hooksEthUsdg);
    }

    /// @notice Authorize/revoke a keeper bot wallet to call processRewardSwap().
    function setKeeper(address keeper, bool allowed) external onlyOwner {
        if (keeper == address(0)) revert ZeroAddress();
        isKeeper[keeper] = allowed;
        emit KeeperUpdated(keeper, allowed);
    }

    function setMarketingWallet(address addr) external onlyOwner {
        if (addr == address(0)) revert ZeroAddress();
        marketingWallet = addr;
    }

    function setMinHoldingForDividend(uint256 amount) external onlyOwner {
        dividendTracker.setMinHoldingForDividend(amount);
    }

    /// @notice Tune the reward-conversion swap rules (defaults match your
    /// spec: 0.25% threshold, 0.25% max per swap, 2 minute cooldown).
    function setSwapParams(uint256 newSwapThresholdBps, uint256 newMaxSwapBps, uint256 newMinSwapInterval) external onlyOwner {
        if (newSwapThresholdBps == 0 || newSwapThresholdBps > 1000) revert InvalidState(); // sanity: <=10%
        if (newMaxSwapBps == 0 || newMaxSwapBps > 1000) revert InvalidState();
        swapThresholdBps = newSwapThresholdBps;
        maxSwapBps = newMaxSwapBps;
        minSwapInterval = newMinSwapInterval;
    }

    function setAutoProcessGasLimit(uint256 gasLimit) external onlyOwner {
        if (gasLimit == 0) revert InvalidState();
        autoProcessGasLimit = gasLimit;
    }

    function setSwapProcessGasLimit(uint256 gasLimit) external onlyOwner {
        if (gasLimit == 0) revert InvalidState();
        swapProcessGasLimit = gasLimit;
    }

    function setBlacklistEnabled(bool enabled) external onlyOwner {
        blacklistEnabled = enabled;
    }

    function setBlacklist(address account, bool isBlacklisted) external onlyOwner {
        if (account == address(0)) revert ZeroAddress();
        blacklist[account] = isBlacklisted;
    }

    function enableTrading() external onlyOwner {
        if (tradingEnabled) revert InvalidState();
        tradingEnabled = true;
        emit TradingEnabled(true, block.timestamp);
    }

    function excludeFromDividends(address account) external onlyOwner {
        dividendTracker.excludeFromDividends(account);
    }

    function batchExcludeFromDividends(address[] calldata accounts) external onlyOwner {
        dividendTracker.batchExcludeFromDividends(accounts);
    }

    function includeInDividends(address account) external onlyOwner {
        dividendTracker.includeInDividends(account, _balances[account]);
    }

    function transferOwnership(address newOwner) public override onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        _transferOwnership(newOwner);
        dividendTracker.setTokenOwner(newOwner);
    }

    // ── Hook callback: buy/sell tax lands here, in-kind (project token) ──

    function onSwapFeeCollected(bool isSell, uint256 marketingAmount, uint256 rewardAmount) external onlyHook nonReentrant {
        uint256 total = marketingAmount + rewardAmount;
        if (total > 0) {
            uint256 pulled = _pullFromHook(total);
            if (pulled < total) {
                marketingAmount = pulled * marketingAmount / total;
                rewardAmount = pulled - marketingAmount;
            }

            pendingMarketingTokens += marketingAmount;
            pendingRewardTokens += rewardAmount;

            emit SwapFeeCollected(isSell, marketingAmount, rewardAmount);
        }
        _processDividendTracker(swapProcessGasLimit, false);
    }

    function _pullFromHook(uint256 amount) internal returns (uint256) {
        uint256 hookBal = _balances[hook];
        if (hookBal < amount) amount = hookBal;
        if (amount == 0) return 0;

        uint256 currentAllowance = _allowances[hook][address(this)];
        if (currentAllowance < amount) revert InsufficientAllowance();
        unchecked { _allowances[hook][address(this)] = currentAllowance - amount; }

        unchecked { _balances[hook] -= amount; }
        _balances[address(this)] += amount;
        emit Transfer(hook, address(this), amount);
        return amount;
    }

    // ── Reward-conversion swap (keeper-triggered, own transaction) ──────

    /// @notice View helper for your keeper bot — mirrors the checks
    /// processRewardSwap() enforces on-chain, so the bot can decide
    /// whether to bother building a tx (and what amountIn to quote a
    /// minUsdgOut against) before spending gas.
    function canSwap() external view returns (bool ready, uint256 amountIn) {
        if (swapping || !swapPathSet || universalRouter == address(0)) return (false, 0);
        uint256 combinedPending = pendingMarketingTokens + pendingRewardTokens;
        uint256 threshold = (initialSupply * swapThresholdBps) / BPS_DENOMINATOR;
        if (combinedPending < threshold) return (false, 0);
        if (block.timestamp < lastSwapTimestamp + minSwapInterval) return (false, 0);

        uint256 cap = (initialSupply * maxSwapBps) / BPS_DENOMINATOR;
        amountIn = combinedPending > cap ? cap : combinedPending;
        ready = amountIn > 0;
    }

    /// @notice Converts up to `maxSwapBps` of pending project-token fees
    /// into USDG by routing project token -> native ETH -> USDG through
    /// Universal Router, then pays marketing + holders in USDG.
    /// @param minUsdgOut Minimum acceptable USDG out for the whole route.
    /// Your keeper should compute this off-chain (same pattern as the
    /// pre-cycle sanity checks your buyback bot already does) and pass a
    /// value a few bps under the current quote. The swap reverts
    /// atomically — including the pending-balance bookkeeping — if the
    /// router can't fill at this minimum, so a stale/bad quote just costs
    /// gas, not funds.
    function processRewardSwap(uint256 minUsdgOut) external onlyKeeper nonReentrant {
        if (swapping) revert AlreadySwapping();
        if (universalRouter == address(0) || permit2 == address(0)) revert RouterNotSet();
        if (!swapPathSet) revert PathNotSet();

        uint256 combinedPending = pendingMarketingTokens + pendingRewardTokens;
        uint256 threshold = (initialSupply * swapThresholdBps) / BPS_DENOMINATOR;
        if (combinedPending < threshold) revert SwapNotReady();
        if (block.timestamp < lastSwapTimestamp + minSwapInterval) revert SwapNotReady();

        uint256 cap = (initialSupply * maxSwapBps) / BPS_DENOMINATOR;
        uint256 amountIn = combinedPending > cap ? cap : combinedPending;
        if (amountIn == 0) revert SwapNotReady();

        uint256 marketingShare = (amountIn * pendingMarketingTokens) / combinedPending;
        uint256 rewardShare = amountIn - marketingShare;

        // Flip the flag BEFORE any external call: the hook reads this via
        // inSwap() to skip taxing this specific swap, and _transfer uses
        // it to allow the internal approval/settlement through.
        swapping = true;
        lastSwapTimestamp = block.timestamp;

        // Effects before interactions: commit the pending-balance
        // decrement now. If the router call below reverts, THIS reverts
        // too (whole tx unwinds), so there's no path where pending gets
        // decremented without the swap actually happening.
        pendingMarketingTokens -= marketingShare;
        pendingRewardTokens -= rewardShare;

        _ensureApprovals(amountIn);

        uint256 usdgBefore = IERC20(dividendToken).balanceOf(address(this));
        _executeRouterSwap(amountIn, minUsdgOut);
        uint256 usdgReceived = IERC20(dividendToken).balanceOf(address(this)) - usdgBefore;

        uint256 marketingUsdg;
        uint256 rewardUsdg;
        if (usdgReceived > 0) {
            marketingUsdg = (usdgReceived * marketingShare) / amountIn;
            rewardUsdg = usdgReceived - marketingUsdg;

            if (marketingUsdg > 0) {
                IERC20(dividendToken).transfer(marketingWallet, marketingUsdg);
            }
            if (rewardUsdg > 0) {
                IERC20(dividendToken).transfer(address(dividendTracker), rewardUsdg);
                try dividendTracker.distributeDividends(rewardUsdg) {
                } catch (bytes memory reason) {
                    emit RewardProcessFailedEvent(reason);
                }
            }
        }

        swapping = false;
        emit RewardSwapAndDistribute(amountIn, usdgReceived, marketingUsdg, rewardUsdg);
    }

    /// @dev Builds the 2-hop V4Router path (token -> native ETH -> USDG) and
    /// fires it through Universal Router's V4_SWAP command in one call:
    /// SWAP_EXACT_IN does the routed swap, SETTLE_ALL pays the router the
    /// input token (pulled from us via Permit2), TAKE_ALL pulls the USDG
    /// output back to us.
    function _executeRouterSwap(uint256 amountIn, uint256 minUsdgOut) internal {
        if (hook == address(0)) revert InvalidState();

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
            currencyIn: Currency.wrap(address(this)),
            path: path,
            amountIn: uint128(amountIn),
            amountOutMinimum: uint128(minUsdgOut)
        });

        bytes memory actions = abi.encodePacked(
            uint8(Actions.SWAP_EXACT_IN),
            uint8(Actions.SETTLE_ALL),
            uint8(Actions.TAKE_ALL)
        );

        bytes[] memory routerParams = new bytes[](3);
        routerParams[0] = abi.encode(swapParams);
        routerParams[1] = abi.encode(Currency.wrap(address(this)), amountIn);
        routerParams[2] = abi.encode(Currency.wrap(dividendToken), minUsdgOut);

        bytes memory commands = abi.encodePacked(uint8(Commands.V4_SWAP));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, routerParams);

        IUniversalRouter(universalRouter).execute(commands, inputs, block.timestamp + 300);
    }

    /// @dev Standard ERC20 approve of this token to Permit2 (once, max —
    /// this contract only ever moves its own project-token balance, so
    /// there's no benefit to re-approving a tight amount each time), then
    /// Permit2-level approval letting Universal Router pull from us,
    /// renewed whenever it's missing or close to expiry.
    function _ensureApprovals(uint256 amount) internal {
        if (_allowances[address(this)][permit2] < amount) {
            _approve(address(this), permit2, type(uint256).max);
        }

        (uint160 currentAllowance, , uint48 expiration) =
            IPermit2(permit2).allowance(address(this), address(this), universalRouter);

        if (currentAllowance < amount || expiration < block.timestamp + PERMIT2_RENEW_MARGIN) {
            IPermit2(permit2).approve(
                address(this),
                universalRouter,
                type(uint160).max,
                uint48(block.timestamp + PERMIT2_APPROVAL_WINDOW)
            );
        }
    }

    /// @notice Force a dividend payout pass on demand, independent of
    /// processRewardSwap() and independent of ordinary trading activity.
    /// Pass 0 to use autoProcessGasLimit.
    function processDividends(uint256 gasLimit) external nonReentrant {
        _processDividendTracker(gasLimit == 0 ? autoProcessGasLimit : gasLimit, true);
    }

    /// @notice Read by the hook to decide whether to tax the current swap.
    function inSwap() external view returns (bool) {
        return swapping;
    }

    function _processDividendTracker(uint256 gasLimit, bool forceProcess) internal {
        if (gasLimit == 0) return;
        try dividendTracker.process(gasLimit) returns (uint256) {
        } catch (bytes memory reason) {
            if (forceProcess) revert RewardProcessFailed(reason);
            emit RewardProcessFailedEvent(reason);
        }
    }

    // ── Views ────────────────────────────────────────────────────────────

    function getWithdrawableDividend(address account) external view returns (uint256) {
        return dividendTracker.withdrawableDividendOf(account);
    }

    function getTotalDividendsDistributed() external view returns (uint256) {
        return dividendTracker.totalDividendsDistributed();
    }

    function pendingRewardSwapTotal() external view returns (uint256) {
        return pendingMarketingTokens + pendingRewardTokens;
    }
}
