// SPDX-License-Identifier: MIT
pragma solidity ^0.8.25;

import {BaseStrategy} from "@octant-core/core/BaseStrategy.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";


error YieldSourceDepositFailed();
error YieldSourceDepositLimit();
error YieldSourceWithdrawFailed();
error ZeroAmount();

interface IYieldSource {
    // ERC-4626 Standard Functions
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);
    function withdraw(uint256 assets, address receiver, address owner) external returns (uint256 shares);
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);
    
    // View Functions
    function balanceOf(address account) external view returns (uint256);
    function convertToAssets(uint256 shares) external view returns (uint256);
    function convertToShares(uint256 assets) external view returns (uint256);
    function totalAssets() external view returns (uint256);
    function asset() external view returns (address);
    
    // Limits
    function maxDeposit(address receiver) external view returns (uint256);
    function maxWithdraw(address owner) external view returns (uint256);
    function maxRedeem(address owner) external view returns (uint256);
}

/**
 * @title YieldDonating Strategy Template
 * @author Octant
 * @notice Template for creating YieldDonating strategies that mint profits to donationAddress
 * @dev This strategy template works with the TokenizedStrategy pattern where
 *      initialization and management functions are handled by a separate contract.
 *      The strategy focuses on the core yield generation logic.
 *
 *      NOTE: To implement permissioned functions you can use the onlyManagement,
 *      onlyEmergencyAuthorized and onlyKeepers modifiers
 */
contract YieldDonatingStrategy is BaseStrategy {
    using SafeERC20 for ERC20;

    /// @notice Morpho MetaMorpho Vault (ERC-4626 compliant)
    IYieldSource public immutable yieldSource;

    /**
     * @param _asset Address of the underlying asset
     * @param _name Strategy name
     * @param _management Address with management role
     * @param _keeper Address with keeper role
     * @param _emergencyAdmin Address with emergency admin role
     * @param _donationAddress Address that receives donated/minted yield
     * @param _enableBurning Whether loss-protection burning from donation address is enabled
     * @param _tokenizedStrategyAddress Address of TokenizedStrategy implementation
     */
    constructor(
        address _yieldSource,
        address _asset,
        string memory _name,
        address _management,
        address _keeper,
        address _emergencyAdmin,
        address _donationAddress,
        bool _enableBurning,
        address _tokenizedStrategyAddress
    )
        BaseStrategy(
            _asset,
            _name,
            _management,
            _keeper,
            _emergencyAdmin,
            _donationAddress,
            _enableBurning,
            _tokenizedStrategyAddress
        )
    {
        yieldSource = IYieldSource(_yieldSource);

        // max allow Yield source to withdraw assets
        ERC20(_asset).forceApprove(_yieldSource, type(uint256).max);

        // TokenizedStrategy initialization will be handled separately
        // This is just a template - the actual initialization depends on
        // the specific TokenizedStrategy implementation being used
    }

    /*//////////////////////////////////////////////////////////////
                NEEDED TO BE OVERRIDDEN BY STRATEGIST
    //////////////////////////////////////////////////////////////*/

    /**
     * @dev Deploy assets into Morpho MetaMorpho Vault (ERC-4626)
     *
     * This function is called at the end of a {deposit} or {mint}
     * call. Meaning that unless a whitelist is implemented it will
     * be entirely permissionless and thus can be sandwiched or otherwise
     * manipulated.
     *
     * @param _amount The amount of 'asset' that the strategy can attempt
     * to deploy.
     */
    function _deployFunds(uint256 _amount) internal override {
        if (_amount == 0) revert ZeroAmount();

        // Check Morpho vault deposit limits
        uint256 maxDeposit;
        try yieldSource.maxDeposit(address(this)) returns (uint256 limit) {
            maxDeposit = limit;
        } catch {
            // If we can't read limits, vault might be paused/broken
            revert YieldSourceDepositFailed();
        }
        
        uint256 amountToDeploy = _amount > maxDeposit ? maxDeposit : _amount;
        
        if (amountToDeploy == 0) {
            // Morpho vault is full or not accepting deposits
            revert YieldSourceDepositFailed();
        }
        
        // Deposit into Morpho MetaMorpho Vault (ERC-4626 compliant)
        try yieldSource.deposit(amountToDeploy, address(this)) {
            // Successfully deployed
        } catch {
            // Deposit failed - vault is broken, paused, or we lack approval
            revert YieldSourceDepositFailed();
        }
    }
    

    /**
     * @dev Withdraw assets from Morpho MetaMorpho Vault (ERC-4626)
     *
     * NOTE: The amount of 'asset' that is already loose has already
     * been accounted for.
     *
     * This function is called during {withdraw} and {redeem} calls.
     * Meaning that unless a whitelist is implemented it will be
     * entirely permissionless and thus can be sandwiched or otherwise
     * manipulated.
     *
     * Should not rely on asset.balanceOf(address(this)) calls other than
     * for diff accounting purposes.
     *
     * Any difference between `_amount` and what is actually freed will be
     * counted as a loss and passed on to the withdrawer. This means
     * care should be taken in times of illiquidity. It may be better to revert
     * if withdraws are simply illiquid so not to realize incorrect losses.
     *
     * @param _amount, The amount of 'asset' to be freed.
     */
    function _freeFunds(uint256 _amount) internal override {
        if (_amount == 0) revert ZeroAmount();

        uint256 idleAssets = asset.balanceOf(address(this));
        
        // If we already have enough idle, no need to withdraw from morpho vault
        if (idleAssets >= _amount) return;

        uint256 amountToFree = _amount - idleAssets;

        // Check Morpho vault withdraw limits
        uint256 maxWithdraw;
        try yieldSource.maxWithdraw(address(this)) returns (uint256 limit) {
            maxWithdraw = limit;
        } catch {
            // If we can't read the limit, assume worst case
            revert YieldSourceWithdrawFailed();
        }
        
        if (amountToFree > maxWithdraw) {
            // If Morpho doesn't have enough liquidity, try to withdraw what's available
            // The difference will be recorded as a loss (slippage/illiquidity)
            amountToFree = maxWithdraw;
        }

        if (amountToFree == 0) {
            // No liquidity available in Morpho vault - this is a problem!
            revert YieldSourceWithdrawFailed();
        }

        // Withdraw from Morpho MetaMorpho Vault (ERC-4626 compliant)
        // Note: withdraw() returns shares burned, not assets received
        // The assets are transferred directly to address(this)
        try yieldSource.withdraw(amountToFree, address(this), address(this)) {
            // Successfully withdrawn
        } catch {
            // Withdrawal failed - critical issue, must revert
            revert YieldSourceWithdrawFailed();
        }
    }

    /**
     * @dev Internal function to harvest all rewards, redeploy any idle
     * funds and return an accurate accounting of all funds currently
     * held by the Strategy.
     *
     * This should do any needed harvesting, rewards selling, accrual,
     * redepositing etc. to get the most accurate view of current assets.
     *
     * NOTE: All applicable assets including loose assets should be
     * accounted for in this function.
     *
     * Care should be taken when relying on oracles or swap values rather
     * than actual amounts as all Strategy profit/loss accounting will
     * be done based on this returned value.
     *
     * This can still be called post a shutdown, a strategist can check
     * `TokenizedStrategy.isShutdown()` to decide if funds should be
     * redeployed or simply realize any profits/losses.
     *
     * @return _totalAssets A trusted and accurate account for the total
     * amount of 'asset' the strategy currently holds including idle funds.
     */
    function _harvestAndReport() internal override returns (uint256 _totalAssets) {
        // 1. Get our share balance in Morpho MetaMorpho Vault
        uint256 ourShares;
        try yieldSource.balanceOf(address(this)) returns (uint256 shares) {
            ourShares = shares;
        } catch {
            ourShares = 0; // If call fails, assume no shares
        }
        
        // 2. Convert shares to assets (includes accrued yield from Morpho markets)
        uint256 deployedAssets;
        if (ourShares > 0) {
            try yieldSource.convertToAssets(ourShares) returns (uint256 assets) {
                deployedAssets = assets;
            } catch {
                deployedAssets = 0; // If conversion fails, assume no assets
            }
        }
        
        // 3. Get idle assets in strategy
        uint256 idleAssets = asset.balanceOf(address(this));
        
        // 4. Return total (MUST include both deployed and idle)
        _totalAssets = deployedAssets + idleAssets;
        
        // Note: If _totalAssets > previous totalAssets, the profit is automatically
        // minted as shares to the dragonRouter (donation address) by the TokenizedStrategy
    }

    /*//////////////////////////////////////////////////////////////
                    OPTIONAL TO OVERRIDE BY STRATEGIST
    //////////////////////////////////////////////////////////////*/

    /**
     * @notice Gets the max amount of `asset` that can be withdrawn.
     * @dev Respects Morpho vault liquidity limits for safe withdrawals.
     *      
     *      IMPORTANT: maxWithdraw(address(this)) checks STRATEGY-level limits, not user limits!
     *      - address(this) = the strategy contract
     *      - Returns: max assets the STRATEGY can withdraw from its Morpho position
     *      - Considers: Strategy's share balance, Morpho liquidity, vault pause state
     * 
     * @return . The available amount that can be withdrawn.
     */
    function availableWithdrawLimit(address /*_owner*/) public view virtual override returns (uint256) {
        // Get maximum withdrawable from Morpho vault (STRATEGY-level limit)
        uint256 morphoMax;
        try yieldSource.maxWithdraw(address(this)) returns (uint256 limit) {
            morphoMax = limit;
        } catch {
            revert YieldSourceWithdrawFailed();
        }
        
        // Add idle assets in strategy
        uint256 idle = asset.balanceOf(address(this));
        
        return morphoMax + idle;
    }

    /**
     * @notice Gets the max amount of `asset` that can be deposited.
     * @dev Respects Morpho vault deposit capacity limits.
     *      
     *      IMPORTANT: maxDeposit(address(this)) checks STRATEGY-level limits, not user limits!
     *      - address(this) = the strategy contract
     *      - Returns: max assets the STRATEGY can deposit into Morpho
     *      - Considers: Morpho vault cap, strategy's approval, vault pause state
     * 
     * @param . The address that will deposit.
     * @return . The available amount that can be deposited.
     */
    function availableDepositLimit(address /*_owner*/) public view virtual override returns (uint256) {
        // Get maximum deposit allowed by Morpho vault (STRATEGY-level limit)
        try yieldSource.maxDeposit(address(this)) returns (uint256 limit) {
            return limit;
        } catch {
            revert YieldSourceDepositLimit();
        }
    }

    /**
     * @dev Optional function for strategist to override that can
     *  be called in between reports.
     *
     * If '_tend' is used tendTrigger() will also need to be overridden.
     *
     * This call can only be called by a permissioned role so may be
     * through protected relays.
     *
     * This can be used to harvest and compound rewards, deposit idle funds,
     * perform needed position maintenance or anything else that doesn't need
     * a full report for.
     *
     *   EX: A strategy that can not deposit funds without getting
     *       sandwiched can use the tend when a certain threshold
     *       of idle to totalAssets has been reached.
     *
     * This will have no effect on PPS of the strategy till report() is called.
     *
     * @param _totalIdle The current amount of idle funds that are available to deploy.
     */
    function _tend(uint256 _totalIdle) internal virtual override {}

    /**
     * @dev Optional trigger to override if tend() will be used by the strategy.
     * This must be implemented if the strategy hopes to invoke _tend().
     *
     * @return . Should return true if tend() should be called by keeper or false if not.
     */
    function _tendTrigger() internal view virtual override returns (bool) {
        return false;
    }

    /**
     * @dev Emergency withdrawal from Morpho vault when strategy is shutdown
     *
     * This allows management to manually withdraw deployed funds from the
     * Morpho vault if a strategy is shutdown.
     *
     * This should attempt to free `_amount`, noting that `_amount` may
     * be more than is currently deployed.
     *
     * NOTE: This will not realize any profits or losses. A separate
     * {report} will be needed in order to record any profit/loss. If
     * a report may need to be called after a shutdown it is important
     * to check if the strategy is shutdown during {_harvestAndReport}
     * so that it does not simply re-deploy all funds that had been freed.
     *
     * @param _amount The amount of asset to attempt to free.
     */
    function _emergencyWithdraw(uint256 _amount) internal virtual override {}
}
