// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/*
    DividendTracker — magnified-dividend-per-share accounting, AMM-agnostic.
    Unchanged from your original logic per your instructions (#3), plus:
      - batchExcludeFromDividends() so you can exclude PoolManager, hook,
        and any router in one call after deployment.
      - excludeFromDividends() no longer reverts if already excluded — it's
        now idempotent, since the token contract's setup flow may call it
        more than once (e.g. re-running deployment scripts).
*/

error TrackerUnauthorized();
error TrackerReentrantCall();
error TrackerNotExcluded();
error TrackerNoSupply();
error TrackerIndexOutOfBounds();
error TrackerMinHoldingMustBePositive();
error TrackerZeroAddress();
error TrackerInvalidRewardToken();
error TrackerInsufficientRewards();
error TrackerUnsupportedRewardToken();

interface IERC20DividendReward {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

contract DividendTracker {
    address public immutable token;        // the DividendAllToken
    address public immutable rewardToken;  // fixed reward token (USDG)
    address public tokenOwner;

    uint256 internal constant magnitude = 2 ** 96;

    mapping(address => int256) internal magnifiedDividendCorrections;
    mapping(address => uint256) internal withdrawnDividends;

    uint256 public totalDividendsDistributed;
    uint256 public magnifiedDividendPerShare;
    uint256 public minHoldingForDividend;

    mapping(address => bool) public excludedFromDividends;
    mapping(address => uint256) public balanceOf;
    mapping(address => uint256) private holderIndex;
    address[] private holders;
    uint256 public lastProcessedIndex;

    uint256 public totalSupply;

    event DividendsDistributed(address indexed from, uint256 amount);
    event DividendWithdrawn(address indexed to, uint256 amount);
    event MinHoldingUpdated(uint256 oldValue, uint256 newValue);
    event ExcludedFromDividends(address indexed account, bool excluded);

    modifier onlyToken() {
        if (msg.sender != token) revert TrackerUnauthorized();
        _;
    }

    modifier onlyTokenOwner() {
        if (msg.sender != tokenOwner && msg.sender != token) revert TrackerUnauthorized();
        _;
    }

    // Belt-and-suspenders alongside onlyToken: even though only the token
    // contract can call process()/distributeDividends(), guard against any
    // reentrant path through them specifically (e.g. if the token contract
    // itself were ever tricked into calling back in, or a future change
    // added another caller). Independent lock from the token's own guard.
    uint256 private _reentrancyStatus = 1;

    modifier nonReentrant() {
        if (_reentrancyStatus == 2) revert TrackerReentrantCall();
        _reentrancyStatus = 2;
        _;
        _reentrancyStatus = 1;
    }

    constructor(
        address _token,
        address _tokenOwner,
        address _rewardToken,
        address _minHoldingExcluded1, // e.g. PoolManager
        address _minHoldingExcluded2, // e.g. hook
        uint256 _minHoldingForDividend
    ) {
        if (_token == address(0) || _tokenOwner == address(0) || _rewardToken == address(0)) {
            revert TrackerZeroAddress();
        }
        if (_rewardToken == _token) revert TrackerInvalidRewardToken();
        if (_minHoldingForDividend == 0) revert TrackerMinHoldingMustBePositive();

        token = _token;
        tokenOwner = _tokenOwner;
        rewardToken = _rewardToken;
        minHoldingForDividend = _minHoldingForDividend;

        excludedFromDividends[_token] = true;
        excludedFromDividends[address(this)] = true;
        excludedFromDividends[address(0)] = true;
        excludedFromDividends[0x000000000000000000000000000000000000dEaD] = true;
        if (_minHoldingExcluded1 != address(0)) excludedFromDividends[_minHoldingExcluded1] = true;
        if (_minHoldingExcluded2 != address(0)) excludedFromDividends[_minHoldingExcluded2] = true;
    }

    function setMinHoldingForDividend(uint256 newMinHolding) external onlyToken {
        if (newMinHolding == 0) revert TrackerMinHoldingMustBePositive();
        uint256 oldValue = minHoldingForDividend;
        minHoldingForDividend = newMinHolding;
        emit MinHoldingUpdated(oldValue, newMinHolding);
    }

    /// @notice Exclude a single address from receiving dividends (e.g. a
    /// newly-created LP position manager, a CEX deposit wallet, etc).
    /// Idempotent — safe to call even if already excluded.
    function excludeFromDividends(address account) public onlyTokenOwner {
        if (!excludedFromDividends[account]) {
            excludedFromDividends[account] = true;
            if (balanceOf[account] > 0) _setBalance(account, 0);
            emit ExcludedFromDividends(account, true);
        }
    }

    /// @notice Exclude several addresses in one call — useful right after
    /// deployment to exclude PoolManager, hook, and any router(s) at once.
    function batchExcludeFromDividends(address[] calldata accounts) external onlyTokenOwner {
        for (uint256 i = 0; i < accounts.length; i++) {
            excludeFromDividends(accounts[i]);
        }
    }

    /// @notice Re-include a previously-excluded account. Only the token
    /// contract can call this (not the owner EOA directly) — inclusion
    /// MUST resync `balanceOf` to the account's real, current token
    /// balance, and only the token contract can supply that truthfully.
    /// Without this resync, a mistakenly-excluded wallet that gets
    /// "fixed" via inclusion would still show 0 tracked balance and
    /// silently earn nothing until its next unrelated transfer.
    function includeInDividends(address account, uint256 currentBalance) external onlyToken {
        if (!excludedFromDividends[account]) revert TrackerNotExcluded();
        excludedFromDividends[account] = false;
        emit ExcludedFromDividends(account, false);

        uint256 eligibleBalance = currentBalance < minHoldingForDividend ? 0 : currentBalance;
        if (eligibleBalance > 0) {
            _setBalance(account, eligibleBalance);
        }
    }

    function distributeDividends(uint256 amount) external onlyToken nonReentrant {
        if (amount == 0) return;
        if (totalSupply == 0) revert TrackerNoSupply();
        if (_rewardBalance() < amount) revert TrackerInsufficientRewards();

        magnifiedDividendPerShare += (amount * magnitude) / totalSupply;
        totalDividendsDistributed += amount;

        emit DividendsDistributed(msg.sender, amount);
    }

    function setBalance(address account, uint256 newBalance) external onlyToken {
        if (excludedFromDividends[account]) return;
        if (newBalance < minHoldingForDividend) newBalance = 0;

        uint256 oldBalance = balanceOf[account];
        if (oldBalance == newBalance) return;

        _setBalance(account, newBalance);
    }

    function withdrawableDividendOf(address account) public view returns (uint256) {
        return _accumulativeDividendOf(account) - withdrawnDividends[account];
    }

    function withdrawnDividendOf(address account) external view returns (uint256) {
        return withdrawnDividends[account];
    }

    function getAccount(address account) external view returns (uint256 withdrawable, uint256 withdrawn) {
        withdrawable = withdrawableDividendOf(account);
        withdrawn = withdrawnDividends[account];
    }

    function rewardBalance() external view returns (uint256) {
        return _rewardBalance();
    }

    function process(uint256 gasLimit) external onlyToken nonReentrant returns (uint256 processed) {
        uint256 effectiveGas = gasLimit == 0 ? 100000 : gasLimit;
        uint256 len = holders.length;
        if (len == 0) return 0;

        uint256 gasUsed;
        uint256 gasLeft = gasleft();
        uint256 iterations;
        uint256 index = lastProcessedIndex;

        while (gasUsed < effectiveGas && iterations < len) {
            unchecked {
                index++;
                if (index >= len) index = 0;
            }

            address account = holders[index];
            uint256 withdrawable = withdrawableDividendOf(account);

            if (withdrawable > 0) {
                if (_rewardBalance() < withdrawable) break;
                // Effects before interaction: mark as withdrawn first, roll
                // back if the transfer turns out to fail. This closes the
                // window a malicious reward-token transfer hook (if one
                // ever existed) could exploit to re-enter and claim the
                // same withdrawable balance twice before it's recorded.
                withdrawnDividends[account] += withdrawable;
                if (_safeRewardTransfer(account, withdrawable)) {
                    processed++;
                    emit DividendWithdrawn(account, withdrawable);
                } else {
                    withdrawnDividends[account] -= withdrawable;
                }
            }

            iterations++;
            uint256 newGasLeft = gasleft();
            if (gasLeft > newGasLeft) {
                unchecked { gasUsed += gasLeft - newGasLeft; }
            }
            gasLeft = newGasLeft;
        }

        lastProcessedIndex = index;
    }

    function setTokenOwner(address newTokenOwner) external onlyToken {
        tokenOwner = newTokenOwner;
    }

    function getHolderAt(uint256 index) external view returns (address) {
        if (index >= holders.length) revert TrackerIndexOutOfBounds();
        return holders[index];
    }

    function getHoldersCount() external view returns (uint256) {
        return holders.length;
    }

    /// @dev Returns withdrawnDividends[account] (not 0) for both the
    /// excluded and below-minimum-holding cases. This makes
    /// withdrawableDividendOf() = 0 in both cases rather than underflowing
    /// and reverting — a wallet that was excluded after already claiming
    /// some dividends would otherwise cause this view function to revert
    /// entirely for as long as it stays excluded (0 - withdrawnDividends
    /// underflows in Solidity 0.8+).
    function _accumulativeDividendOf(address account) internal view returns (uint256) {
        if (excludedFromDividends[account]) return withdrawnDividends[account];
        if (balanceOf[account] < minHoldingForDividend) return withdrawnDividends[account];

        int256 accumulative = int256(balanceOf[account] * magnifiedDividendPerShare)
            - magnifiedDividendCorrections[account];

        if (accumulative < 0) return withdrawnDividends[account];
        return uint256(accumulative) / magnitude;
    }

    function _setBalance(address account, uint256 newBalance) internal {
        uint256 oldBalance = balanceOf[account];
        balanceOf[account] = newBalance;

        if (oldBalance > 0) {
            magnifiedDividendCorrections[account] -= int256(oldBalance * magnifiedDividendPerShare);
            _removeHolder(account);
        }
        if (newBalance > 0) {
            magnifiedDividendCorrections[account] += int256(newBalance * magnifiedDividendPerShare);
            _addHolder(account);
        }

        totalSupply = totalSupply - oldBalance + newBalance;
    }

    function _addHolder(address account) internal {
        if (holderIndex[account] == 0) {
            holders.push(account);
            holderIndex[account] = holders.length;
        }
    }

    function _removeHolder(address account) internal {
        uint256 index = holderIndex[account];
        if (index == 0) return;

        uint256 lastIndex = holders.length;
        if (index != lastIndex) {
            address lastHolder = holders[lastIndex - 1];
            holders[index - 1] = lastHolder;
            holderIndex[lastHolder] = index;
        }
        holders.pop();
        holderIndex[account] = 0;
    }

    function _rewardBalance() internal view returns (uint256) {
        return IERC20DividendReward(rewardToken).balanceOf(address(this));
    }

    function _safeRewardTransfer(address to, uint256 amount) internal returns (bool) {
        uint256 trackerBefore = _rewardBalance();
        uint256 recipientBefore = IERC20DividendReward(rewardToken).balanceOf(to);

        (bool success, bytes memory data) = rewardToken.call(
            abi.encodeWithSelector(IERC20DividendReward.transfer.selector, to, amount)
        );
        if (!success || (data.length != 0 && !abi.decode(data, (bool)))) return false;

        uint256 trackerAfter = _rewardBalance();
        uint256 recipientAfter = IERC20DividendReward(rewardToken).balanceOf(to);

        if (trackerBefore < trackerAfter || trackerBefore - trackerAfter != amount) {
            revert TrackerUnsupportedRewardToken();
        }
        if (recipientAfter < recipientBefore || recipientAfter - recipientBefore != amount) {
            revert TrackerUnsupportedRewardToken();
        }
        return true;
    }
}
