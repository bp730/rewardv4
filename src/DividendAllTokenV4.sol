// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
    DividendAllTokenV4 — buy/sell-only tax token for Uniswap V4.

    Scope, per your spec:
      - Tax applies ONLY on buy/sell (never on plain wallet-to-wallet transfers).
      - Tax splits two ways: marketingWallet + holder dividends.
      - No LP fee bucket at all.
      - Dividends always pay out in a fixed reward token (USDG) — no same-token
        dividend mode, so no reflection/rebase accounting needed. Balances are
        plain ERC20 balances.

    How tax actually gets collected (V4 constraint, see migration guide):
      This contract does NOT deduct tax inside _transfer for swaps — it can't,
      because swap settlement with PoolManager expects exact amounts and a
      fee-on-transfer skim there would desync PoolManager's accounting.
      Instead: DividendAllHook (a separate contract) skims the tax during
      beforeSwap via BeforeSwapDelta, claims it from PoolManager, and hands it
      to this contract via onSwapFeeCollected() — a plain (untaxed) transfer,
      since it doesn't touch PoolManager.

    NOT YET DONE / YOUR DECISIONS STILL NEEDED:
      - Fill in constructor addresses (marketingWallet, dividendToken=USDG,
        basePoolToken, universalRouter) for Robinhood Chain.
      - This has not been compiled against pinned v4-core/v4-periphery/
        universal-router versions yet. Do that in Foundry before deploying.
      - Get this audited before putting real liquidity behind it — it moves
        pooled dividend funds and trusts a hook contract with elevated rights.
*/

import {DividendTracker} from "./DividendTracker.sol";

error ZeroAddress();
error NotOwner();
error Unauthorized();
error InsufficientBalance();
error InsufficientAllowance();
error Blacklisted();
error TradingNotEnabled();
error TaxRateTooHigh();
error DecimalsOverflow();
error ZeroSupply();
error InvalidState();
error RewardSwapFailed(bytes reason);
error RewardDistributionFailed(bytes reason);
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

/// @dev Minimal Universal Router interface — confirm against the exact
/// deployed version (2.1.1 on Robinhood Chain) before relying on this.
interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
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

    address public marketingWallet;
    address public dividendToken;      // fixed reward token, e.g. USDG
    address public basePoolToken;      // the other side of your main pool
    address public universalRouter;    // Universal Router on Robinhood Chain
    address public hook;               // DividendAllHook — the only caller of onSwapFeeCollected
    DividendTracker public dividendTracker;

    // Buy/sell tax rates, in bps of the swap amount. No transfer tax exists.
    uint256 public buyMarketingFee;
    uint256 public buyRewardFee;
    uint256 public sellMarketingFee;
    uint256 public sellRewardFee;

    mapping(address => bool) public blacklist;
    bool public blacklistEnabled;

    bool public tradingEnabled;

    uint256 public pendingRewards;              // token units awaiting swap -> USDG
    uint256 public rewardTriggerThreshold;
    uint256 public autoProcessGasLimit;
    bool private inSwap;

    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 private constant BPS_DENOMINATOR = 10000;
    uint256 public constant MAX_TAX_BPS = 2500; // 25% per-side sanity cap
    uint256 public constant DEFAULT_SWAP_SLIPPAGE_BPS = 500;

    event RewardSwapAndDistribute(uint256 tokenAmount, uint256 rewardAmount);
    event RewardSwapFailedEvent(uint256 tokenAmount, bytes reason);
    event RewardProcessFailedEvent(bytes reason);
    event SwapFeeCollected(bool indexed isSell, uint256 marketingAmount, uint256 rewardAmount);

    modifier onlyHook() {
        if (msg.sender != hook) revert Unauthorized();
        _;
    }

    modifier onlyTracker() {
        if (msg.sender != address(dividendTracker)) revert Unauthorized();
        _;
    }

    struct CreateParams {
        string name;
        string symbol;
        uint8 decimals;
        uint256 totalSupply;
        address receiveAddress;
        address marketingWallet;
        address dividendToken;     // USDG
        address basePoolToken;
        address universalRouter;
        uint256 buyMarketingFee;
        uint256 buyRewardFee;
        uint256 sellMarketingFee;
        uint256 sellRewardFee;
        uint256 minHoldingForDividend;
        uint256 rewardTriggerThreshold;
        uint256 autoProcessGasLimit;
    }

    constructor(CreateParams memory params) {
        if (params.decimals > 18) revert DecimalsOverflow();
        if (params.totalSupply == 0) revert ZeroSupply();
        if (params.receiveAddress == address(0)) revert ZeroAddress();
        if (params.marketingWallet == address(0)) revert ZeroAddress();
        if (params.dividendToken == address(0)) revert ZeroAddress();
        if (params.dividendToken == address(this)) revert InvalidState();
        if (params.basePoolToken == address(0)) revert ZeroAddress();
        if (params.universalRouter == address(0)) revert ZeroAddress();
        if (params.minHoldingForDividend == 0) revert InvalidState();
        if (params.rewardTriggerThreshold == 0) revert InvalidState();
        if (params.autoProcessGasLimit == 0) revert InvalidState();

        _validateTaxRates(params.buyMarketingFee, params.buyRewardFee);
        _validateTaxRates(params.sellMarketingFee, params.sellRewardFee);

        _name = params.name;
        _symbol = params.symbol;
        _decimals = params.decimals;
        _tTotal = params.totalSupply * 10 ** params.decimals;

        marketingWallet = params.marketingWallet;
        dividendToken = params.dividendToken;
        basePoolToken = params.basePoolToken;
        universalRouter = params.universalRouter;

        buyMarketingFee = params.buyMarketingFee;
        buyRewardFee = params.buyRewardFee;
        sellMarketingFee = params.sellMarketingFee;
        sellRewardFee = params.sellRewardFee;

        rewardTriggerThreshold = params.rewardTriggerThreshold;
        autoProcessGasLimit = params.autoProcessGasLimit;

        dividendTracker = new DividendTracker(
            address(this),
            params.receiveAddress,
            params.dividendToken,
            address(0), // fill with PoolManager address after you know it, via excludeFromDividends()
            address(0), // fill with hook address after setHook()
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
    function totalSupply() public view override returns (uint256) { return _tTotal; }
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

    /// @dev No tax logic here at all — buy/sell tax is taken by the hook
    /// before tokens ever reach a plain transfer. This function only moves
    /// balances and keeps the dividend tracker's view of holders current.
    function _transfer(address from, address to, uint256 amount) internal {
        if (from == address(0) || to == address(0)) revert ZeroAddress();
        if (_balances[from] < amount) revert InsufficientBalance();
        if (blacklistEnabled && (blacklist[from] || blacklist[to])) revert Blacklisted();
        if (!tradingEnabled && from != owner() && to != owner() && !inSwap) revert TradingNotEnabled();

        unchecked { _balances[from] -= amount; }
        _balances[to] += amount;
        emit Transfer(from, to, amount);

        if (!inSwap) {
            dividendTracker.setBalance(from, _balances[from]);
            dividendTracker.setBalance(to, _balances[to]);
        }
    }

    // ── Admin ────────────────────────────────────────────────────────────

    function setHook(address newHook) external onlyOwner {
        if (newHook == address(0)) revert ZeroAddress();
        hook = newHook;
    }

    function setMarketingWallet(address addr) external onlyOwner {
        if (addr == address(0)) revert ZeroAddress();
        marketingWallet = addr;
    }

    function setTaxRates(
        uint256 newBuyMarketingFee,
        uint256 newBuyRewardFee,
        uint256 newSellMarketingFee,
        uint256 newSellRewardFee
    ) external onlyOwner {
        _validateTaxRates(newBuyMarketingFee, newBuyRewardFee);
        _validateTaxRates(newSellMarketingFee, newSellRewardFee);
        buyMarketingFee = newBuyMarketingFee;
        buyRewardFee = newBuyRewardFee;
        sellMarketingFee = newSellMarketingFee;
        sellRewardFee = newSellRewardFee;
    }

    function _validateTaxRates(uint256 marketingFee, uint256 rewardFee) internal pure {
        if (marketingFee > MAX_TAX_BPS || rewardFee > MAX_TAX_BPS) revert TaxRateTooHigh();
    }

    function setMinHoldingForDividend(uint256 amount) external onlyOwner {
        if (amount == 0) revert MinHoldingMustBePositive();
        try dividendTracker.setMinHoldingForDividend(amount) {} catch { revert SetMinHoldingFailed(); }
        minHoldingForDividend = amount;
    }

    function setRewardTriggerThreshold(uint256 amount) external onlyOwner {
        if (amount == 0) revert InvalidState();
        rewardTriggerThreshold = amount;
    }

    function setAutoProcessGasLimit(uint256 gasLimit) external onlyOwner {
        if (gasLimit == 0) revert InvalidState();
        autoProcessGasLimit = gasLimit;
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
    }

    function excludeFromDividends(address account) external onlyOwner {
        dividendTracker.excludeFromDividends(account);
    }

    function includeInDividends(address account) external onlyOwner {
        dividendTracker.includeInDividends(account);
    }

    function transferOwnership(address newOwner) public override onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        _transferOwnership(newOwner);
        dividendTracker.setTokenOwner(newOwner);
    }

    // ── Hook callback: this is where buy/sell tax actually lands ────────

    /// @notice Called by the trusted hook after it has skimmed tax from a
    /// swap and approved this contract to pull it. Splits into marketing
    /// (sent immediately) and reward (accumulated, later swapped to USDG
    /// and distributed to holders). No tax is re-applied here.
    function onSwapFeeCollected(bool isSell, uint256 marketingAmount, uint256 rewardAmount) external onlyHook {
        uint256 total = marketingAmount + rewardAmount;
        if (total == 0) return;

        uint256 pulled = _pullFromHook(total);
        if (pulled < total) {
            // Hook sent less than promised (shouldn't happen if hook is correct) — scale down.
            marketingAmount = pulled * marketingAmount / total;
            rewardAmount = pulled - marketingAmount;
        }

        if (marketingAmount > 0) {
            _balances[address(this)] -= marketingAmount;
            _balances[marketingWallet] += marketingAmount;
            emit Transfer(address(this), marketingWallet, marketingAmount);
        }
        if (rewardAmount > 0) {
            pendingRewards += rewardAmount;
        }

        emit SwapFeeCollected(isSell, marketingAmount, rewardAmount);

        if (pendingRewards >= rewardTriggerThreshold) {
            _swapAndDistribute(false);
            _processDividendTracker(autoProcessGasLimit, false);
        }
    }

    /// @dev Pulls tokens the hook must have approve()'d this contract for.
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

    // ── Reward swap + distribution ──────────────────────────────────────

    function processDividend(uint256 gasLimit) external onlyOwner {
        uint256 processGas = gasLimit == 0 ? autoProcessGasLimit : gasLimit;
        if (processGas == 0) revert InvalidState();
        _swapAndDistribute(true);
        _processDividendTracker(processGas, true);
    }

    /// @dev Swaps accumulated `token` -> `dividendToken` (USDG) via Universal
    /// Router, then hands the proceeds to the tracker for distribution.
    ///
    /// PLACEHOLDER: the actual Universal Router V4_SWAP command encoding
    /// (Commands.V4_SWAP + Actions.SWAP_EXACT_IN_SINGLE / SETTLE_ALL / TAKE_ALL)
    /// needs to be filled in against the pinned Universal Router version —
    /// see the migration guide, section "reward swap". Do not deploy with
    /// this left unimplemented.
    function _swapAndDistribute(bool forceSwap) internal {
        uint256 amountToSwap = pendingRewards;
        if (amountToSwap == 0) return;
        if (!forceSwap && amountToSwap < rewardTriggerThreshold) return;
        if (dividendTracker.totalSupply() == 0) return;

        uint256 contractBalance = _balances[address(this)];
        if (amountToSwap > contractBalance) amountToSwap = contractBalance;
        if (amountToSwap == 0) return;

        if (_allowances[address(this)][universalRouter] < amountToSwap) {
            _approve(address(this), universalRouter, type(uint256).max);
        }

        uint256 rewardBefore = IERC20(dividendToken).balanceOf(address(dividendTracker));

        inSwap = true;
        // TODO: encode and call IUniversalRouter(universalRouter).execute(...)
        // to swap `amountToSwap` of `address(this)` -> `dividendToken`,
        // sending output directly to address(dividendTracker).
        // Wrap in try/catch exactly like the swap call below once implemented:
        //
        // try IUniversalRouter(universalRouter).execute(commands, inputs, block.timestamp) {
        //     inSwap = false;
        // } catch (bytes memory reason) {
        //     inSwap = false;
        //     if (forceSwap) revert RewardSwapFailed(reason);
        //     emit RewardSwapFailedEvent(amountToSwap, reason);
        //     return;
        // }
        inSwap = false;
        // Remove the next line once the real swap call above is wired in —
        // it exists only so this file's control flow reads correctly as a skeleton.
        return;

        // pendingRewards -= amountToSwap; // uncomment once swap call above is live

        // uint256 rewardAfter = IERC20(dividendToken).balanceOf(address(dividendTracker));
        // uint256 rewardReceived = rewardAfter > rewardBefore ? rewardAfter - rewardBefore : 0;
        // if (rewardReceived == 0) return;

        // try dividendTracker.distributeDividends(rewardReceived) {
        // } catch (bytes memory reason) {
        //     if (forceSwap) revert RewardDistributionFailed(reason);
        //     emit RewardProcessFailedEvent(reason);
        //     return;
        // }
        // emit RewardSwapAndDistribute(amountToSwap, rewardReceived);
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
}
