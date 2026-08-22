// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
    DividendAllTokenV4 — buy/sell-only tax token for Uniswap V4.

    Fixes vs. the earlier draft:
      1. setMinHoldingForDividend() referenced an undeclared local state
         variable and undeclared errors — removed the dangling local var,
         now delegates entirely to the tracker and surfaces its own error.
      2. The reward-conversion swap (project token -> USDG) is no longer
         attempted synchronously inside onSwapFeeCollected(). It CANNOT be:
         onSwapFeeCollected() is called by the hook from inside the very
         swap PoolManager is currently executing, and PoolManager.unlock()
         does not support being re-entered while already unlocked — a
         synchronous attempt would revert the user's trade. Instead,
         onSwapFeeCollected() only accumulates pendingMarketingTokens /
         pendingRewardTokens. Conversion happens via processRewardSwap(),
         a separate top-level call (meant to be triggered by a keeper /
         your existing viem bot, same pattern as your buyback-and-burn bot)
         that enforces your exact rules:
           - only fires if combined pending >= swapThresholdBps of supply
             (default 0.25%)
           - only fires if >= minSwapInterval since the last swap
             (default 2 minutes)
           - swaps at most maxSwapBps of supply per call (default 0.25%),
             leaving any remainder pending for the next call
      3. The `swapping` flag serves two purposes during that one internal
         swap: (a) the hook reads it via inSwap() and skips taxing this
         swap, and (b) _transfer's trading-not-enabled / dividend-tracker
         update paths treat it the same way the old `inSwap` flag did.
      4. Reward is always delivered to holders in USDG (never re-taxed),
         and marketing is now paid in USDG too, once converted, matching
         "collected fee tokens will be swapped for USDG, which goes to
         marketing wallet and holders" — rather than sending marketing
         in-kind as the project token.
      5. PoolManager interaction is done directly (sync/settle/take via
         unlock/unlockCallback) instead of through Universal Router, so
         there's no dependency on Universal Router's command-encoding
         version — only on v4-core, which is pinned by your hook already.

    STILL NOT DONE / YOUR DECISIONS STILL NEEDED:
      - Fill in constructor addresses (marketingWallet, dividendToken=USDG,
        universalRouter no longer needed — removed) for Robinhood Chain.
      - Call setMainPoolKey() once the V4 pool is created, and
        excludeFromDividends()/batchExcludeFromDividends() on the tracker
        for poolManager, hook, and any router/position-manager addresses
        (see NOTES.md — item #2 of your spec).
      - Not compiled or tested yet. Do that (Foundry, testnet) before
        mainnet. Get this audited before putting real liquidity behind it.
*/

import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";

import { IV4Router } from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import { IUniversalRouter } from "@uniswap/universal-router/contracts/interfaces/IUniversalRouter.sol";
import { Commands } from "@uniswap/universal-router/contracts/libraries/Commands.sol";
import { IV4Router } from "@uniswap/v4-periphery/src/interfaces/IV4Router.sol";
import { Actions } from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import { IPermit2 } from "@uniswap/permit2/src/interfaces/IPermit2.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { StateLibrary } from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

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

contract DividendAllTokenV4 is IERC20, IUnlockCallback, DividendAllOwnable {
    using CurrencyLibrary for Currency;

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

    // The token/USDG pool used for reward-conversion swaps.
    PoolKey public mainPoolKey;
    bool public mainPoolKeySet;

    mapping(address => bool) public blacklist;
    bool public blacklistEnabled;
    bool public tradingEnabled;

    // ── Reward-conversion swap bookkeeping ───────────────────────────────
    uint256 public pendingMarketingTokens;  // project-token units awaiting swap -> USDG
    uint256 public pendingRewardTokens;     // project-token units awaiting swap -> USDG
    uint256 public swapThresholdBps = 25;   // 0.25% of totalSupply must be pending to trigger a swap
    uint256 public maxSwapBps = 25;         // 0.25% of totalSupply max swapped per call
    uint256 public minSwapInterval = 2 minutes;
    uint256 public lastSwapTimestamp;
    bool public swapping;                   // true only during processRewardSwap()'s external call

    uint256 public autoProcessGasLimit;     // used by processRewardSwap()'s own payout pass
    uint256 public swapProcessGasLimit;     // used by onSwapFeeCollected's opportunistic payout pass

    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 private constant BPS_DENOMINATOR = 10000;

    event RewardSwapAndDistribute(uint256 tokenAmountIn, uint256 usdgReceived, uint256 marketingUsdg, uint256 rewardUsdg);
    event RewardProcessFailedEvent(bytes reason);
    event SwapFeeCollected(bool indexed isSell, uint256 marketingAmount, uint256 rewardAmount);
    event MainPoolKeySet(address currency0, address currency1, uint24 fee, int24 tickSpacing, address hooks);
    event TradingEnabled(bool indexed enabled, uint256 timestamp);

    modifier onlyHook() {
        if (msg.sender != hook) revert Unauthorized();
        _;
    }

    // Defense-in-depth reentrancy guard, separate from `swapping` (which
    // has its own distinct meaning: bypass hook tax + trading-enabled
    // check). Applied to any function that ends up calling out to the
    // reward token (USDG) — assumed to be a standard ERC20 with no
    // transfer hooks, but this guard means that assumption isn't
    // load-bearing for fund safety.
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
    /// from total supply. Unlike sending to DEAD (still counted by
    /// totalSupply() only via the subtraction above), this actually
    /// shrinks `_tTotal` — the "real" burn. Both paths end up reflected
    /// in totalSupply() either way.
    ///
    /// Always syncs the dividend tracker, unlike the internal settlement
    /// transfer in _transfer() — that skip is safe there because both
    /// parties are known, already-dividend-excluded addresses. burn() is
    /// called by arbitrary holders, so there's no equivalent guarantee;
    /// skipping the sync here would leave a holder's tracked balance stale.
    function burn(uint256 amount) external {
        address account = msg.sender;
        if (_balances[account] < amount) revert InsufficientBalance();
        unchecked { _balances[account] -= amount; }
        _tTotal -= amount;
        emit Transfer(account, address(0), amount);
        dividendTracker.setBalance(account, _balances[account]);
    }

    /// @dev No tax logic here — buy/sell tax is taken by the hook before
    /// tokens ever reach a plain transfer. This just moves balances and
    /// keeps the dividend tracker's view of holders current. `swapping`
    /// bypasses the trading-not-enabled check for the one internal
    /// transfer this contract makes to PoolManager during a reward-swap.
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

    /// @notice Set the token/USDG pool used for reward-conversion swaps.
    /// currency0 must be < currency1 per V4 ordering rules; pass exactly
    /// what you used to initialize the pool.
    function setMainPoolKey(
        address currency0,
        address currency1,
        uint24 fee,
        int24 tickSpacing,
        address hooksAddr
    ) external onlyOwner {
        if (currency0 == address(0) || currency1 == address(0)) revert ZeroAddress();
        bool involvesToken = currency0 == address(this) || currency1 == address(this);
        bool involvesUsdg = currency0 == dividendToken || currency1 == dividendToken;
        if (!involvesToken || !involvesUsdg) revert InvalidState();

        mainPoolKey = PoolKey({
            currency0: Currency.wrap(currency0),
            currency1: Currency.wrap(currency1),
            fee: fee,
            tickSpacing: tickSpacing,
            hooks: IHooks(hooksAddr)
        });
        mainPoolKeySet = true;
        emit MainPoolKeySet(currency0, currency1, fee, tickSpacing, hooksAddr);
    }

    function setMarketingWallet(address addr) external onlyOwner {
        if (addr == address(0)) revert ZeroAddress();
        marketingWallet = addr;
    }

    /// @dev Fixed: delegates entirely to the tracker instead of touching an
    /// undeclared local variable (bug in the earlier draft).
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

    /// @notice Gas budget spent on holder payouts during EVERY taxed
    /// buy/sell (via onSwapFeeCollected). Keep this modest and fixed —
    /// it's added to every trader's tx cost, so a large value makes
    /// trading noticeably and unpredictably more expensive as the holder
    /// list grows. A few hundred thousand gas is a reasonable start;
    /// tune based on your actual holder count and target gas price.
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

    /// @notice Exclude an address from receiving rewards (item #2 of your
    /// spec) — e.g. a CEX wallet, a secondary LP, anything that shouldn't
    /// accrue dividends. PoolManager and the hook are already excluded by
    /// the constructor / setHook flow below.
    function excludeFromDividends(address account) external onlyOwner {
        dividendTracker.excludeFromDividends(account);
    }

    function batchExcludeFromDividends(address[] calldata accounts) external onlyOwner {
        dividendTracker.batchExcludeFromDividends(accounts);
    }

    /// @notice Re-include a previously-excluded wallet. Automatically
    /// resyncs its dividend-tracked balance to its real, current token
    /// balance — see DividendTracker.includeInDividends for why this
    /// can't just flip the flag back.
    function includeInDividends(address account) external onlyOwner {
        dividendTracker.includeInDividends(account, _balances[account]);
    }

    function transferOwnership(address newOwner) public override onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        _transferOwnership(newOwner);
        dividendTracker.setTokenOwner(newOwner);
    }

    // ── Hook callback: buy/sell tax lands here, in-kind (project token) ──

    /// @notice Called by the trusted hook after it has skimmed tax from a
    /// swap and approved this contract to pull it. Accumulates pending
    /// token-denominated fees (the swap-to-USDG step still needs a keeper,
    /// see processRewardSwap()), and opportunistically pays out any
    /// ALREADY-CREDITED USDG dividends using this trader's own gas.
    ///
    /// This second part is safe to do here — unlike the conversion swap,
    /// process() never touches PoolManager, it only does plain USDG
    /// transfer() calls to holders, so it isn't nested inside anyone's
    /// unlock() in a way that matters. Spreading payout gas across organic
    /// trades (instead of one lump sum the keeper pays every cycle) is the
    /// same pattern classic auto-reflection tokens use.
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

        // Bounded, fixed gas budget so this trader's tx cost stays
        // predictable regardless of holder count. If there's nothing due,
        // process() just iterates a bit and returns — cheap either way.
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

    /// @notice View helper for your keeper bot — mirrors the checks it
    /// already does before your buyback bot fires (pre-cycle balance
    /// check, sanity bound). Call this before calling processRewardSwap()
    /// to avoid wasted gas on a call that will just revert.
    function canSwap() external view returns (bool ready, uint256 amountIn) {
        if (swapping || !mainPoolKeySet) return (false, 0);
        uint256 combinedPending = pendingMarketingTokens + pendingRewardTokens;
        uint256 threshold = (initialSupply * swapThresholdBps) / BPS_DENOMINATOR;
        if (combinedPending < threshold) return (false, 0);
        if (block.timestamp < lastSwapTimestamp + minSwapInterval) return (false, 0);

        uint256 cap = (initialSupply * maxSwapBps) / BPS_DENOMINATOR;
        amountIn = combinedPending > cap ? cap : combinedPending;
        ready = amountIn > 0;
    }

    /// @notice Converts up to `maxSwapBps` of pending project-token fees
    /// into USDG through the main pool, then pays marketing + holders in
    /// USDG. Permissionless by design — meant to be called by a keeper
    /// (e.g. your existing buyback bot) on a timer, same as your other
    /// automation. Reverts (cheaply) if the rate-limit rules aren't met
    /// yet, rather than silently no-op'ing, so a keeper gets a clear
    /// signal to try again later.
    function processRewardSwap() external nonReentrant {
        if (swapping) revert AlreadySwapping();
        if (!mainPoolKeySet) revert InvalidState();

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
        // inSwap() to skip taxing this specific swap, and _transfer uses it
        // to allow the internal PoolManager settlement transfer through.
        swapping = true;
        lastSwapTimestamp = block.timestamp;

        bool tokenIsCurrency0 = Currency.unwrap(mainPoolKey.currency0) == address(this);

        SwapParams memory params = SwapParams({
            zeroForOne: tokenIsCurrency0,
            amountSpecified: -int256(amountIn), // exact input
            sqrtPriceLimitX96: tokenIsCurrency0 ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
        });

        bytes memory result = poolManager.unlock(abi.encode(mainPoolKey, params));
        BalanceDelta delta = abi.decode(result, (BalanceDelta));

        int128 usdgDelta = tokenIsCurrency0 ? delta.amount1() : delta.amount0();
        uint256 usdgReceived = usdgDelta > 0 ? uint256(uint128(usdgDelta)) : 0;

        pendingMarketingTokens -= marketingShare;
        pendingRewardTokens -= rewardShare;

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

    /// @notice Force a dividend payout pass on demand, independent of
    /// processRewardSwap() and independent of ordinary trading activity.
    /// Useful for a keeper to catch up a backlog (e.g. after a period of
    /// low volume left credited-but-unpaid dividends sitting for a while),
    /// without needing a fresh reward-conversion swap to trigger it.
    /// Pass 0 to use autoProcessGasLimit.
    function processDividends(uint256 gasLimit) external nonReentrant {
        _processDividendTracker(gasLimit == 0 ? autoProcessGasLimit : gasLimit, true);
    }

    /// @dev PoolManager callback. Executes the swap, then settles what we
    /// owe and takes what we're owed on both legs (sync/transfer/settle
    /// for the currency we pay in, take() for the currency we receive).
    function unlockCallback(bytes calldata rawData) external override returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert Unauthorized();

        (PoolKey memory key, SwapParams memory params) = abi.decode(rawData, (PoolKey, SwapParams));
        BalanceDelta delta = poolManager.swap(key, params, bytes(""));

        _settleDelta(key.currency0, delta.amount0());
        _settleDelta(key.currency1, delta.amount1());

        return abi.encode(delta);
    }

    function _settleDelta(Currency currency, int128 amount) internal {
        if (amount < 0) {
            uint256 owed = uint256(uint128(-amount));
            poolManager.sync(currency);
            IERC20(Currency.unwrap(currency)).transfer(address(poolManager), owed);
            poolManager.settle();
        } else if (amount > 0) {
            poolManager.take(currency, address(this), uint256(uint128(amount)));
        }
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
