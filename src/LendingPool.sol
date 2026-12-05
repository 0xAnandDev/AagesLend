// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IERC3156FlashBorrower} from "@openzeppelin/contracts/interfaces/IERC3156FlashBorrower.sol";
import {IERC3156FlashLender} from "@openzeppelin/contracts/interfaces/IERC3156FlashLender.sol";

import {ALToken} from "./tokens/ALToken.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";
import {IInterestRateModel} from "./interfaces/IInterestRateModel.sol";
import {ILendingPool} from "./interfaces/ILendingPool.sol";

/// @title LendingPool
/// @author AagesLend
/// @notice Over-collateralized money market. Users supply assets to earn interest (receiving ALToken
///         shares), borrow other assets against enabled collateral, and anyone can liquidate an account
///         whose health factor drops below 1.
/// @dev Design notes:
///      - Every state-changing entry point accrues interest on the markets it touches before reading state.
///        Views simulate pending accrual, so cross-market health checks always use up-to-date debt.
///      - Market cash is tracked internally, never via `balanceOf`, so token donations cannot move the
///        share price (first-depositor inflation attack). Share math also uses a virtual share/asset of 1.
///      - Rounding always favors the protocol: shares minted and collateral valued round down; shares
///        burned, debt owed and debt valued round up.
///      - Admin functions can only be called by the PoolConfigurator, which holds the roles (timelocked admin,
///        bounded risk admin, guardian). Each market has a freeze flag (no new supply, borrow or collateral) and
///        per-action pause flags. Repay, liquidate and withdrawals that can't hurt a borrower's health are
///        never blocked.
///      - Borrowing is blocked while the oracle reports that a secondary price source disagrees with the
///        primary for the borrowed asset or any of the borrower's collateral.
///      - Bad debt not covered by reserves is socialized to suppliers and recorded as the market's `deficit`,
///        which reserves or a backstop can pay back later.
///      - Flash loans (EIP-3156) lend idle cash for one transaction. The fee goes to protocol reserves. The
///        callback cannot re-enter the pool, so share prices can't be read or used while cash is out.
///      - Fee-on-transfer and rebasing tokens are not supported.
contract LendingPool is ILendingPool, IERC3156FlashLender, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using Math for uint256;

    // ---------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------

    uint256 public constant WAD = 1e18;
    uint256 public constant BPS = 10_000;
    uint256 public constant SECONDS_PER_YEAR = 365 days;
    /// @notice Max markets, which bounds the gas of every health-factor loop.
    uint256 public constant MAX_ASSETS = 10;
    /// @notice Share of a borrower's debt in one asset that a single liquidation may repay.
    uint256 public constant CLOSE_FACTOR_BPS = 5000;
    /// @notice Below this health factor the whole debt may be liquidated at once.
    uint256 public constant FULL_LIQUIDATION_HF = 0.95e18;
    uint256 public constant MAX_LIQUIDATION_BONUS_BPS = 2000;
    uint256 public constant MAX_RESERVE_FACTOR_BPS = 5000;
    /// @notice Flash loan fee, in bps of the amount borrowed (0.09%).
    uint256 public constant FLASH_LOAN_FEE_BPS = 9;
    bytes32 internal constant FLASH_LOAN_CALLBACK_SUCCESS = keccak256("ERC3156FlashBorrower.onFlashLoan");
    /// @notice Market flag bits (see `setMarketFlags`).
    uint8 public constant FLAG_FROZEN = 1; // no new supply, borrow, flash loan or collateral enable
    uint8 public constant FLAG_SUPPLY_PAUSED = 2;
    uint8 public constant FLAG_BORROW_PAUSED = 4; // also blocks flash loans
    uint8 public constant FLAG_WITHDRAW_PAUSED = 8; // only blocks moves of collateral that backs debt

    // ---------------------------------------------------------------------
    // Types and storage
    // ---------------------------------------------------------------------

    /// @param ltv Max borrow power of collateral, in bps (7500 = can borrow $75 per $100).
    /// @param liquidationThreshold Collateral weight in the health factor, in bps. Must be > ltv.
    /// @param liquidationBonus Discount a liquidator gets on seized collateral, in bps.
    /// @param reserveFactor Share of borrow interest kept by the protocol, in bps.
    /// @param supplyCap Max total supplied, in token units. 0 = no cap.
    /// @param borrowCap Max total borrowed, in token units. 0 = no cap.
    struct AssetConfig {
        uint16 ltv;
        uint16 liquidationThreshold;
        uint16 liquidationBonus;
        uint16 reserveFactor;
        bool borrowEnabled;
        uint256 supplyCap;
        uint256 borrowCap;
    }

    struct Market {
        bool listed;
        uint8 decimals;
        uint40 lastAccrual;
        uint8 flags; // FLAG_* bits
        ALToken alToken;
        IInterestRateModel irm;
        AssetConfig config;
        uint256 cash; // underlying held for this market (excludes donations)
        uint256 totalScaledDebt; // sum of users' scaled debt
        uint256 borrowIndex; // 1e18-scaled, grows with interest
        uint256 reserves; // protocol's share of interest, part of `cash + debt`
        uint256 deficit; // bad debt not covered by reserves (already socialized), still to be paid back
    }

    struct AccountData {
        uint256 collateralUsd; // 1e18 USD
        uint256 debtUsd; // 1e18 USD
        uint256 borrowLimitUsd; // collateral weighted by LTV
        uint256 liquidationLimitUsd; // collateral weighted by liquidation threshold
        uint256 healthFactor; // 1e18 = 1.0; type(uint256).max with no debt
    }

    struct MarketView {
        address asset;
        address alToken;
        uint8 decimals;
        AssetConfig config;
        uint256 cash;
        uint256 totalDebt;
        uint256 reserves;
        uint256 totalSupplied; // cash + debt - reserves
        uint256 utilization; // 1e18 = 100%
        uint256 borrowRate; // annual, 1e18 = 100%
        uint256 supplyRate; // annual, 1e18 = 100%
        uint256 exchangeRate; // underlying units redeemable for 1e18 shares
        uint256 price; // 1e18 USD per whole token
        uint8 flags; // FLAG_* bits
        uint256 deficit;
    }

    /// @notice The only address allowed to call admin functions. Holds and enforces the roles.
    address public immutable configurator;
    IPriceOracle public oracle;
    /// @notice Liquidation dust threshold in 1e18 USD (0 = off). A position whose debt or collateral in the
    ///         liquidated markets is worth less than this can be liquidated in full, and a liquidation may not
    ///         leave debt, or collateral backing remaining debt, worth less than half of it.
    uint256 public dustThresholdUsd;
    address[] internal _assets;
    mapping(address asset => Market) internal _markets;
    /// @notice user => asset => scaled debt (debt = scaled * borrowIndex / 1e18).
    mapping(address user => mapping(address asset => uint256)) public scaledDebtOf;
    /// @notice user => asset => whether the supplied asset counts as collateral.
    mapping(address user => mapping(address asset => bool)) public isCollateral;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    event MarketListed(address indexed asset, address indexed alToken, address irm);
    event AssetConfigUpdated(address indexed asset, AssetConfig config);
    event InterestRateModelUpdated(address indexed asset, address irm);
    event OracleUpdated(address indexed oracle);
    event InterestAccrued(address indexed asset, uint256 interest, uint256 borrowIndex, uint256 reserves);
    event Supply(
        address indexed asset, address indexed caller, address indexed onBehalfOf, uint256 assets, uint256 shares
    );
    event Withdraw(address indexed asset, address indexed user, address indexed to, uint256 assets, uint256 shares);
    event Borrow(address indexed asset, address indexed user, uint256 amount, uint256 scaledAmount);
    event Repay(address indexed asset, address indexed payer, address indexed onBehalfOf, uint256 amount);
    event CollateralToggled(address indexed user, address indexed asset, bool enabled);
    event Liquidation(
        address indexed liquidator,
        address indexed borrower,
        address indexed debtAsset,
        address collateralAsset,
        uint256 debtRepaid,
        uint256 collateralSeized,
        uint256 sharesSeized
    );
    event BadDebtWrittenOff(address indexed borrower, address indexed asset, uint256 amount, uint256 coveredByReserves);
    event ReservesWithdrawn(address indexed asset, address indexed to, uint256 amount);
    event FlashLoan(
        address indexed receiver, address indexed initiator, address indexed asset, uint256 amount, uint256 fee
    );
    event MarketFlagsUpdated(address indexed asset, uint8 flags);
    event DustThresholdUpdated(uint256 thresholdUsd);
    event DeficitCovered(address indexed asset, address indexed payer, uint256 amount, bool fromReserves);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error ZeroAddress();
    error ZeroAmount();
    error MarketNotListed(address asset);
    error MarketAlreadyListed(address asset);
    error TooManyMarkets();
    error InvalidConfig();
    error SupplyCapExceeded();
    error BorrowCapExceeded();
    error BorrowNotEnabled();
    error InsufficientLiquidity();
    error InsufficientShares();
    error ExceedsBorrowLimit();
    error NotCollateral();
    error NoDebt();
    error HealthyPosition();
    error SelfLiquidation();
    error OnlyALToken();
    error InvalidALToken();
    error FlashLoanCallbackFailed();
    error OnlyConfigurator();
    error MarketFrozen(address asset);
    error ActionPaused(address asset);
    error PriceDeviation(address asset);
    error DustLeftover();

    // ---------------------------------------------------------------------
    // Constructor
    // ---------------------------------------------------------------------

    constructor(address configurator_, address oracle_) {
        if (configurator_ == address(0) || oracle_ == address(0)) revert ZeroAddress();
        configurator = configurator_;
        oracle = IPriceOracle(oracle_);
        emit OracleUpdated(oracle_);
    }

    modifier onlyConfigurator() {
        _onlyConfigurator();
        _;
    }

    function _onlyConfigurator() internal view {
        if (msg.sender != configurator) revert OnlyConfigurator();
    }

    // ---------------------------------------------------------------------
    // User actions
    // ---------------------------------------------------------------------

    /// @notice Supply `amount` of `asset` and mint ALToken shares to `onBehalfOf`.
    /// @dev A user's own first supply of an asset with LTV > 0 enables it as collateral automatically.
    ///      Supplying on behalf of someone else never changes their collateral settings (prevents griefing a
    ///      user by making their health checks depend on an extra price feed).
    function supply(address asset, uint256 amount, address onBehalfOf) external nonReentrant returns (uint256 shares) {
        if (amount == 0) revert ZeroAmount();
        if (onBehalfOf == address(0)) revert ZeroAddress();
        Market storage m = _accrue(asset);
        _checkFlags(asset, m.flags, FLAG_SUPPLY_PAUSED);

        uint256 supplied = _totalSupplied(m);
        if (m.config.supplyCap != 0 && supplied + amount > m.config.supplyCap) revert SupplyCapExceeded();

        shares = _toShares(m, supplied, amount, Math.Rounding.Floor);
        if (shares == 0) revert ZeroAmount();

        IERC20(asset).safeTransferFrom(msg.sender, address(this), amount);
        m.cash += amount;

        bool firstSupply = m.alToken.balanceOf(onBehalfOf) == 0;
        m.alToken.mint(onBehalfOf, shares);
        if (firstSupply && onBehalfOf == msg.sender && m.config.ltv > 0 && !isCollateral[onBehalfOf][asset]) {
            isCollateral[onBehalfOf][asset] = true;
            emit CollateralToggled(onBehalfOf, asset, true);
        }

        emit Supply(asset, msg.sender, onBehalfOf, amount, shares);
    }

    /// @notice Withdraw `amount` of `asset` to `to`. Pass type(uint256).max to withdraw everything.
    /// @dev Never blocked for a user with no debt or for a non-collateral supply. While the market's withdrawals
    ///      are paused, a borrower can't withdraw collateral that backs their debt.
    function withdraw(address asset, uint256 amount, address to) external nonReentrant returns (uint256 withdrawn) {
        if (amount == 0) revert ZeroAmount();
        if (to == address(0)) revert ZeroAddress();
        Market storage m = _accrue(asset);

        uint256 balance = m.alToken.balanceOf(msg.sender);
        uint256 supplied = _totalSupplied(m);
        uint256 shares;
        if (amount == type(uint256).max) {
            shares = balance;
            withdrawn = _toAssets(m, supplied, shares, Math.Rounding.Floor);
        } else {
            shares = _toShares(m, supplied, amount, Math.Rounding.Ceil);
            withdrawn = amount;
        }
        if (shares == 0 || withdrawn == 0) revert ZeroAmount();
        if (shares > balance) revert InsufficientShares();
        if (withdrawn > m.cash) revert InsufficientLiquidity();

        m.alToken.burn(msg.sender, shares);
        m.cash -= withdrawn;

        _checkCollateralMove(msg.sender, asset, m.flags);

        IERC20(asset).safeTransfer(to, withdrawn);
        emit Withdraw(asset, msg.sender, to, withdrawn, shares);
    }

    /// @notice Borrow `amount` of `asset` against the caller's enabled collateral.
    function borrow(address asset, uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        Market storage m = _accrue(asset);
        _checkFlags(asset, m.flags, FLAG_BORROW_PAUSED);
        if (!m.config.borrowEnabled) revert BorrowNotEnabled();
        if (amount > m.cash) revert InsufficientLiquidity();

        uint256 scaled = amount.mulDiv(WAD, m.borrowIndex, Math.Rounding.Ceil);
        scaledDebtOf[msg.sender][asset] += scaled;
        m.totalScaledDebt += scaled;
        if (m.config.borrowCap != 0 && _totalDebt(m) > m.config.borrowCap) revert BorrowCapExceeded();
        m.cash -= amount;

        _requireWithinBorrowLimit(msg.sender);
        _requireNoPriceDeviation(msg.sender, asset);

        IERC20(asset).safeTransfer(msg.sender, amount);
        emit Borrow(asset, msg.sender, amount, scaled);
    }

    /// @notice Repay up to `amount` of `onBehalfOf`'s debt in `asset`. Pass type(uint256).max to repay all.
    /// @return paid The amount actually pulled from the caller.
    function repay(address asset, uint256 amount, address onBehalfOf) external nonReentrant returns (uint256 paid) {
        if (amount == 0) revert ZeroAmount();
        Market storage m = _accrue(asset);
        paid = _repay(m, asset, msg.sender, onBehalfOf, amount);
    }

    /// @notice Enable or disable a supplied asset as collateral.
    function setCollateral(address asset, bool enabled) external nonReentrant {
        Market storage m = _accrue(asset);
        if (enabled) {
            if (m.config.ltv == 0) revert NotCollateral();
            if (m.flags & FLAG_FROZEN != 0) revert MarketFrozen(asset);
            isCollateral[msg.sender][asset] = true;
        } else {
            if (m.flags & FLAG_WITHDRAW_PAUSED != 0 && _hasDebt(msg.sender)) revert ActionPaused(asset);
            isCollateral[msg.sender][asset] = false;
            _requireWithinBorrowLimit(msg.sender);
        }
        emit CollateralToggled(msg.sender, asset, enabled);
    }

    /// @notice Repay part of an unhealthy borrower's debt and receive their collateral (as ALToken
    ///         shares) at a discount. Up to 50% of the debt per call, or 100% when HF < 0.95.
    /// @dev If the collateral can't cover the repay plus bonus, the liquidator gets all of it and repays
    ///      proportionally less. If the borrower is left with debt and no supply at all, the remaining debt is
    ///      written off (bad debt), first against protocol reserves, then shared by suppliers.
    /// @return repaid Debt repaid by the liquidator.
    /// @return seized Collateral (in underlying units) transferred to the liquidator as shares.
    function liquidate(address collateralAsset, address debtAsset, address borrower, uint256 repayAmount)
        external
        nonReentrant
        returns (uint256 repaid, uint256 seized)
    {
        if (borrower == msg.sender) revert SelfLiquidation();
        if (repayAmount == 0) revert ZeroAmount();
        Market storage dm = _accrue(debtAsset);
        Market storage cm = _accrue(collateralAsset);
        if (!isCollateral[borrower][collateralAsset]) revert NotCollateral();

        uint256 hf = _accountData(borrower).healthFactor;
        if (hf >= WAD) revert HealthyPosition();

        uint256 debt = _debtOf(dm, scaledDebtOf[borrower][debtAsset]);
        if (debt == 0) revert NoDebt();
        uint256 maxRepay = debt;
        if (hf >= FULL_LIQUIDATION_HF && !_isDustPosition(dm, cm, debtAsset, collateralAsset, borrower, debt)) {
            maxRepay = debt * CLOSE_FACTOR_BPS / BPS;
        }
        repaid = repayAmount < maxRepay ? repayAmount : maxRepay;

        uint256 sharesSeized;
        (repaid, seized, sharesSeized) = _computeSeize(dm, cm, debtAsset, collateralAsset, borrower, repaid);
        if (sharesSeized == 0) revert ZeroAmount();
        _checkDustLeftover(cm, debtAsset, collateralAsset, borrower, debt - repaid, sharesSeized);

        // repaid can round to 0 only when sweeping dust collateral; the write-off below then clears the debt.
        if (repaid != 0) _repay(dm, debtAsset, msg.sender, borrower, repaid);
        // Trusted call to this market's own ALToken (no hooks); the whole function is nonReentrant.
        // slither-disable-next-line reentrancy-no-eth
        cm.alToken.seize(borrower, msg.sender, sharesSeized);

        emit Liquidation(msg.sender, borrower, debtAsset, collateralAsset, repaid, seized, sharesSeized);

        if (!_hasAnySupply(borrower)) _writeOffBadDebt(borrower);
    }

    // ---------------------------------------------------------------------
    // Flash loans (EIP-3156)
    // ---------------------------------------------------------------------

    /// @inheritdoc IERC3156FlashLender
    function maxFlashLoan(address token) external view returns (uint256) {
        Market storage m = _markets[token];
        return m.listed && m.flags & (FLAG_FROZEN | FLAG_BORROW_PAUSED) == 0 ? m.cash : 0;
    }

    /// @inheritdoc IERC3156FlashLender
    function flashFee(address token, uint256 amount) public view returns (uint256) {
        if (!_markets[token].listed) revert MarketNotListed(token);
        return amount.mulDiv(FLASH_LOAN_FEE_BPS, BPS, Math.Rounding.Ceil);
    }

    /// @notice Lend `amount` of `token` to `receiver` for the length of its `onFlashLoan` callback. The receiver
    ///         must approve the pool for `amount + fee`, which is pulled back after the callback.
    /// @dev `nonReentrant`: the receiver can't call back into the pool while the cash is out, so no share price
    ///      or health check ever sees the temporarily missing cash. The fee is added to cash and reserves together,
    ///      so suppliers' claims are unchanged and the protocol keeps the fee.
    function flashLoan(IERC3156FlashBorrower receiver, address token, uint256 amount, bytes calldata data)
        external
        nonReentrant
        returns (bool)
    {
        if (amount == 0) revert ZeroAmount();
        Market storage m = _accrue(token);
        _checkFlags(token, m.flags, FLAG_BORROW_PAUSED);
        if (amount > m.cash) revert InsufficientLiquidity();
        uint256 fee = flashFee(token, amount);

        IERC20(token).safeTransfer(address(receiver), amount);
        if (receiver.onFlashLoan(msg.sender, token, amount, fee, data) != FLASH_LOAN_CALLBACK_SUCCESS) {
            revert FlashLoanCallbackFailed();
        }
        // EIP-3156: the lender pulls principal + fee from the receiver, which approved it inside onFlashLoan.
        // slither-disable-next-line arbitrary-send-erc20
        IERC20(token).safeTransferFrom(address(receiver), address(this), amount + fee);

        m.cash += fee;
        m.reserves += fee;
        emit FlashLoan(address(receiver), msg.sender, token, amount, fee);
        return true;
    }

    // ---------------------------------------------------------------------
    // ALToken hook
    // ---------------------------------------------------------------------

    /// @inheritdoc ILendingPool
    function validateTransfer(address asset, address from) external view {
        Market storage m = _markets[asset];
        if (msg.sender != address(m.alToken)) revert OnlyALToken();
        if (isCollateral[from][asset]) _checkCollateralMove(from, asset, m.flags);
    }

    // ---------------------------------------------------------------------
    // Admin (PoolConfigurator only: roles, timelock and change bounds are enforced there)
    // ---------------------------------------------------------------------

    /// @notice List a new market with its pre-deployed ALToken.
    /// @dev The ALToken is deployed separately (keeps this contract under the 24 KB size limit) and must
    ///      point at this pool and `asset`, match its decimals and have no supply yet.
    function listMarket(address asset, address alToken, address irm, AssetConfig calldata config)
        external
        onlyConfigurator
    {
        if (asset == address(0) || alToken == address(0) || irm == address(0)) revert ZeroAddress();
        if (_markets[asset].listed) revert MarketAlreadyListed(asset);
        if (_assets.length >= MAX_ASSETS) revert TooManyMarkets();
        _validateConfig(config);

        uint8 dec = IERC20Metadata(asset).decimals();
        ALToken token = ALToken(alToken);
        if (
            token.pool() != address(this) || token.underlying() != asset || token.decimals() != dec
                || token.totalSupply() != 0
        ) revert InvalidALToken();

        Market storage m = _markets[asset];
        m.listed = true;
        m.decimals = dec;
        m.lastAccrual = uint40(block.timestamp);
        m.alToken = token;
        m.irm = IInterestRateModel(irm);
        m.config = config;
        m.borrowIndex = WAD;
        _assets.push(asset);

        emit MarketListed(asset, address(token), irm);
        emit AssetConfigUpdated(asset, config);
    }

    function setAssetConfig(address asset, AssetConfig calldata config) external onlyConfigurator {
        _validateConfig(config);
        Market storage m = _accrue(asset);
        m.config = config;
        emit AssetConfigUpdated(asset, config);
    }

    function setInterestRateModel(address asset, address irm) external onlyConfigurator {
        if (irm == address(0)) revert ZeroAddress();
        Market storage m = _accrue(asset);
        m.irm = IInterestRateModel(irm);
        emit InterestRateModelUpdated(asset, irm);
    }

    function setOracle(address oracle_) external onlyConfigurator {
        if (oracle_ == address(0)) revert ZeroAddress();
        oracle = IPriceOracle(oracle_);
        emit OracleUpdated(oracle_);
    }

    /// @notice Send accrued protocol reserves to `to`.
    function withdrawReserves(address asset, uint256 amount, address to) external onlyConfigurator nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        Market storage m = _accrue(asset);
        if (amount > m.reserves || amount > m.cash) revert InsufficientLiquidity();
        m.reserves -= amount;
        m.cash -= amount;
        IERC20(asset).safeTransfer(to, amount);
        emit ReservesWithdrawn(asset, to, amount);
    }

    /// @notice Set a market's FLAG_* bits (freeze and per-action pauses).
    function setMarketFlags(address asset, uint8 flags) external onlyConfigurator {
        Market storage m = _accrue(asset);
        m.flags = flags;
        emit MarketFlagsUpdated(asset, flags);
    }

    function setDustThreshold(uint256 thresholdUsd) external onlyConfigurator {
        dustThresholdUsd = thresholdUsd;
        emit DustThresholdUpdated(thresholdUsd);
    }

    /// @notice Pay back up to `amount` of a market's deficit out of its protocol reserves (reserves come first in
    ///         the loss order). Moves value from the protocol to suppliers; no tokens move.
    function absorbDeficitWithReserves(address asset, uint256 amount) external onlyConfigurator {
        Market storage m = _accrue(asset);
        if (amount > m.deficit) amount = m.deficit;
        if (amount > m.reserves) amount = m.reserves;
        m.reserves -= amount;
        m.deficit -= amount;
        emit DeficitCovered(asset, msg.sender, amount, true);
    }

    /// @notice Anyone (treasury, backstop, insurer) can pay back a market's deficit with fresh tokens, which
    ///         restores suppliers' share price.
    function coverDeficit(address asset, uint256 amount) external nonReentrant returns (uint256 paid) {
        Market storage m = _accrue(asset);
        paid = amount < m.deficit ? amount : m.deficit;
        if (paid == 0) revert ZeroAmount();
        m.deficit -= paid;
        m.cash += paid;
        IERC20(asset).safeTransferFrom(msg.sender, address(this), paid);
        emit DeficitCovered(asset, msg.sender, paid, false);
    }

    /// @notice Accrue interest on a market without doing anything else (keepers, tests).
    function accrueInterest(address asset) external {
        _accrue(asset);
    }

    // ---------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------

    function getAssets() external view returns (address[] memory) {
        return _assets;
    }

    function getAssetConfig(address asset) external view returns (AssetConfig memory) {
        return _markets[asset].config;
    }

    function getALToken(address asset) external view returns (address) {
        return address(_markets[asset].alToken);
    }

    /// @notice Sum of all users' scaled debt in a market (for off-chain checks and invariant tests).
    function getTotalScaledDebt(address asset) external view returns (uint256) {
        return _markets[asset].totalScaledDebt;
    }

    /// @notice Account totals in USD (1e18) and health factor, including interest not yet accrued.
    function getUserAccountData(address user) external view returns (AccountData memory) {
        return _accountData(user);
    }

    /// @notice A user's position in one market, including interest not yet accrued.
    function getUserPosition(address user, address asset)
        external
        view
        returns (uint256 supplied, uint256 shares, uint256 debt, bool collateralEnabled)
    {
        Market memory m = _simulate(asset);
        shares = m.alToken.balanceOf(user);
        supplied = _toAssets(m, _totalSupplied(m), shares, Math.Rounding.Floor);
        debt = _debtOf(m, scaledDebtOf[user][asset]);
        collateralEnabled = isCollateral[user][asset];
    }

    /// @notice Current debt of `user` in `asset`, including interest not yet accrued.
    function debtOf(address user, address asset) external view returns (uint256) {
        Market memory m = _simulate(asset);
        return _debtOf(m, scaledDebtOf[user][asset]);
    }

    /// @notice Underlying redeemable for `shares` of the market's ALToken.
    function convertToAssets(address asset, uint256 shares) external view returns (uint256) {
        Market memory m = _simulate(asset);
        return _toAssets(m, _totalSupplied(m), shares, Math.Rounding.Floor);
    }

    /// @notice Everything the frontend needs about one market in one call.
    function getMarket(address asset) public view returns (MarketView memory v) {
        Market memory m = _simulate(asset);
        v.asset = asset;
        v.alToken = address(m.alToken);
        v.decimals = m.decimals;
        v.config = m.config;
        v.cash = m.cash;
        v.totalDebt = _totalDebt(m);
        v.reserves = m.reserves;
        v.totalSupplied = _totalSupplied(m);
        v.utilization = _utilization(m);
        v.borrowRate = m.irm.getBorrowRatePerSecond(v.utilization) * SECONDS_PER_YEAR;
        v.supplyRate = v.borrowRate * v.utilization * (BPS - m.config.reserveFactor) / (WAD * BPS);
        v.exchangeRate = _toAssets(m, v.totalSupplied, WAD, Math.Rounding.Floor);
        v.flags = m.flags;
        v.deficit = m.deficit;
        try oracle.getPrice(asset) returns (uint256 p) {
            v.price = p;
        } catch {}
    }

    function getAllMarkets() external view returns (MarketView[] memory views) {
        uint256 n = _assets.length;
        views = new MarketView[](n);
        for (uint256 i; i < n; ++i) {
            views[i] = getMarket(_assets[i]);
        }
    }

    // ---------------------------------------------------------------------
    // Internal: interest
    // ---------------------------------------------------------------------

    /// @dev Accrue interest on `asset` and return its storage pointer. Reverts if not listed.
    function _accrue(address asset) internal returns (Market storage m) {
        m = _markets[asset];
        if (!m.listed) revert MarketNotListed(asset);
        if (m.lastAccrual == block.timestamp) return m;

        (uint256 newIndex, uint256 interest) = _pendingInterest(m);
        m.borrowIndex = newIndex;
        m.reserves += interest * m.config.reserveFactor / BPS;
        m.lastAccrual = uint40(block.timestamp);
        emit InterestAccrued(asset, interest, newIndex, m.reserves);
    }

    /// @dev Copy of the market with pending interest applied, for views.
    function _simulate(address asset) internal view returns (Market memory m) {
        m = _markets[asset];
        if (!m.listed) revert MarketNotListed(asset);
        if (m.lastAccrual == block.timestamp) return m;
        (uint256 newIndex, uint256 interest) = _pendingInterest(m);
        m.borrowIndex = newIndex;
        m.reserves += interest * m.config.reserveFactor / BPS;
    }

    /// @dev Linear interest since last accrual: index *= 1 + rate * dt.
    function _pendingInterest(Market memory m) internal view returns (uint256 newIndex, uint256 interest) {
        uint256 dt = block.timestamp - m.lastAccrual;
        uint256 totalDebt = _totalDebt(m);
        if (dt == 0 || totalDebt == 0) return (m.borrowIndex, 0);
        uint256 factor = m.irm.getBorrowRatePerSecond(_utilization(m)) * dt;
        interest = totalDebt.mulDiv(factor, WAD);
        newIndex = m.borrowIndex + m.borrowIndex.mulDiv(factor, WAD);
    }

    function _totalDebt(Market memory m) internal pure returns (uint256) {
        return m.totalScaledDebt.mulDiv(m.borrowIndex, WAD, Math.Rounding.Ceil);
    }

    function _debtOf(Market memory m, uint256 scaled) internal pure returns (uint256) {
        return scaled.mulDiv(m.borrowIndex, WAD, Math.Rounding.Ceil);
    }

    /// @dev What suppliers collectively own: cash + outstanding debt - protocol reserves.
    function _totalSupplied(Market memory m) internal pure returns (uint256) {
        uint256 gross = m.cash + _totalDebt(m);
        return gross > m.reserves ? gross - m.reserves : 0;
    }

    function _utilization(Market memory m) internal pure returns (uint256) {
        uint256 debt = _totalDebt(m);
        uint256 supplied = _totalSupplied(m);
        if (debt == 0 || supplied == 0) return 0;
        uint256 u = debt.mulDiv(WAD, supplied);
        return u > WAD ? WAD : u;
    }

    // ---------------------------------------------------------------------
    // Internal: share math (virtual 1 share / 1 asset offset)
    // ---------------------------------------------------------------------

    function _toShares(Market memory m, uint256 supplied, uint256 assets, Math.Rounding r)
        internal
        view
        returns (uint256)
    {
        return assets.mulDiv(m.alToken.totalSupply() + 1, supplied + 1, r);
    }

    function _toAssets(Market memory m, uint256 supplied, uint256 shares, Math.Rounding r)
        internal
        view
        returns (uint256)
    {
        return shares.mulDiv(supplied + 1, m.alToken.totalSupply() + 1, r);
    }

    // ---------------------------------------------------------------------
    // Internal: accounting
    // ---------------------------------------------------------------------

    function _repay(Market storage m, address asset, address payer, address onBehalfOf, uint256 amount)
        internal
        returns (uint256 paid)
    {
        uint256 scaled = scaledDebtOf[onBehalfOf][asset];
        uint256 debt = _debtOf(m, scaled);
        if (debt == 0) revert NoDebt();

        paid = amount < debt ? amount : debt;
        uint256 scaledBurn = paid == debt ? scaled : paid.mulDiv(WAD, m.borrowIndex, Math.Rounding.Floor);

        scaledDebtOf[onBehalfOf][asset] = scaled - scaledBurn;
        m.totalScaledDebt -= scaledBurn;
        m.cash += paid;

        IERC20(asset).safeTransferFrom(payer, address(this), paid);
        emit Repay(asset, payer, onBehalfOf, paid);
    }

    struct SeizeVars {
        uint256 debtPrice;
        uint256 collPrice;
        uint256 debtUnit;
        uint256 collUnit;
        uint256 bonusBps;
        uint256 balance;
        uint256 supplied;
        uint256 available;
    }

    function _computeSeize(
        Market storage dm,
        Market storage cm,
        address debtAsset,
        address collateralAsset,
        address borrower,
        uint256 repay_
    ) internal view returns (uint256 repaid, uint256 seized, uint256 shares) {
        // slither-disable-next-line uninitialized-local
        SeizeVars memory v; // every field is assigned below; a struct only to avoid stack-too-deep
        v.debtPrice = oracle.getPrice(debtAsset);
        v.collPrice = oracle.getPrice(collateralAsset);
        v.debtUnit = 10 ** dm.decimals;
        v.collUnit = 10 ** cm.decimals;
        v.bonusBps = BPS + cm.config.liquidationBonus;

        // USD value of the repay, then collateral worth that value plus the bonus. Round down (protocol side).
        uint256 repayUsd = repay_.mulDiv(v.debtPrice, v.debtUnit);
        seized = repayUsd.mulDiv(v.bonusBps * v.collUnit, BPS * v.collPrice);

        v.balance = cm.alToken.balanceOf(borrower);
        v.supplied = _totalSupplied(cm);
        v.available = _toAssets(cm, v.supplied, v.balance, Math.Rounding.Floor);

        if (seized >= v.available) {
            // Not enough collateral: take all of it and repay only what it is worth (rounded up).
            seized = v.available;
            shares = v.balance;
            uint256 collUsd = v.available.mulDiv(v.collPrice, v.collUnit);
            repaid = collUsd.mulDiv(BPS * v.debtUnit, v.bonusBps * v.debtPrice, Math.Rounding.Ceil);
            if (repaid > repay_) repaid = repay_;
        } else {
            repaid = repay_;
            shares = _toShares(cm, v.supplied, seized, Math.Rounding.Floor);
        }
    }

    /// @dev Any supply counts, collateral or not: debt is only forgiven once the borrower holds nothing in the
    ///      pool. Otherwise someone could keep a non-collateral deposit and have their debt written off.
    function _hasAnySupply(address user) internal view returns (bool) {
        uint256 n = _assets.length;
        for (uint256 i; i < n; ++i) {
            if (_markets[_assets[i]].alToken.balanceOf(user) > 0) return true;
        }
        return false;
    }

    /// @dev Remove all remaining debt of a borrower with no collateral. Reserves absorb it first.
    function _writeOffBadDebt(address user) internal {
        uint256 n = _assets.length;
        for (uint256 i; i < n; ++i) {
            address a = _assets[i];
            uint256 scaled = scaledDebtOf[user][a];
            if (scaled == 0) continue;
            Market storage m = _accrue(a);
            uint256 amount = _debtOf(m, scaled);
            scaledDebtOf[user][a] = 0;
            m.totalScaledDebt -= scaled;
            uint256 covered = amount < m.reserves ? amount : m.reserves;
            m.reserves -= covered;
            m.deficit += amount - covered;
            emit BadDebtWrittenOff(user, a, amount, covered);
        }
    }

    function _accountData(address user) internal view returns (AccountData memory d) {
        uint256 n = _assets.length;
        for (uint256 i; i < n; ++i) {
            address a = _assets[i];
            bool coll = isCollateral[user][a];
            uint256 shares = coll ? _markets[a].alToken.balanceOf(user) : 0;
            uint256 scaled = scaledDebtOf[user][a];
            if (shares == 0 && scaled == 0) continue;

            Market memory m = _simulate(a);
            uint256 price = oracle.getPrice(a);
            uint256 unit = 10 ** m.decimals;

            if (shares != 0) {
                uint256 assets = _toAssets(m, _totalSupplied(m), shares, Math.Rounding.Floor);
                uint256 usd = assets.mulDiv(price, unit);
                d.collateralUsd += usd;
                d.borrowLimitUsd += usd * m.config.ltv / BPS;
                d.liquidationLimitUsd += usd * m.config.liquidationThreshold / BPS;
            }
            if (scaled != 0) {
                d.debtUsd += _debtOf(m, scaled).mulDiv(price, unit, Math.Rounding.Ceil);
            }
        }
        d.healthFactor = d.debtUsd == 0 ? type(uint256).max : d.liquidationLimitUsd.mulDiv(WAD, d.debtUsd);
    }

    /// @dev Borrow, withdraw, transfer and collateral changes must leave debt within the LTV limit
    ///      (stricter than HF >= 1, so a user can't withdraw straight to the edge of liquidation).
    function _requireWithinBorrowLimit(address user) internal view {
        if (!_hasDebt(user)) return;
        AccountData memory d = _accountData(user);
        if (d.debtUsd > d.borrowLimitUsd) revert ExceedsBorrowLimit();
    }

    function _hasDebt(address user) internal view returns (bool) {
        uint256 n = _assets.length;
        for (uint256 i; i < n; ++i) {
            if (scaledDebtOf[user][_assets[i]] != 0) return true;
        }
        return false;
    }

    /// @dev Frozen blocks every action that adds risk; `pausedBit` is the action's own pause flag.
    function _checkFlags(address asset, uint8 flags, uint8 pausedBit) internal pure {
        if (flags & FLAG_FROZEN != 0) revert MarketFrozen(asset);
        if (flags & pausedBit != 0) revert ActionPaused(asset);
    }

    /// @dev Collateral leaving a borrower's account (withdraw, transfer, collateral off): blocked while the
    ///      market's withdrawals are paused, and must keep debt within the borrow limit. Users with no debt are
    ///      never blocked.
    function _checkCollateralMove(address user, address asset, uint8 flags) internal view {
        if (!_hasDebt(user)) return;
        if (flags & FLAG_WITHDRAW_PAUSED != 0 && isCollateral[user][asset]) revert ActionPaused(asset);
        AccountData memory d = _accountData(user);
        if (d.debtUsd > d.borrowLimitUsd) revert ExceedsBorrowLimit();
    }

    /// @dev New debt is refused while a secondary price source disagrees with the primary for the borrowed asset
    ///      or for any of the borrower's collateral (a manipulated collateral price is the usual attack).
    function _requireNoPriceDeviation(address user, address asset) internal view {
        if (oracle.isPriceDeviated(asset)) revert PriceDeviation(asset);
        uint256 n = _assets.length;
        for (uint256 i; i < n; ++i) {
            address a = _assets[i];
            if (isCollateral[user][a] && oracle.isPriceDeviated(a)) revert PriceDeviation(a);
        }
    }

    /// @dev USD value of `amount` of a market's underlying (rounded down).
    function _usd(address asset, uint8 decimals, uint256 amount) internal view returns (uint256) {
        return amount.mulDiv(oracle.getPrice(asset), 10 ** decimals);
    }

    function _isDustPosition(
        Market storage dm,
        Market storage cm,
        address debtAsset,
        address collateralAsset,
        address borrower,
        uint256 debt
    ) internal view returns (bool) {
        uint256 dust = dustThresholdUsd;
        if (dust == 0) return false;
        if (_usd(debtAsset, dm.decimals, debt) < dust) return true;
        uint256 coll = _toAssets(cm, _totalSupplied(cm), cm.alToken.balanceOf(borrower), Math.Rounding.Floor);
        return _usd(collateralAsset, cm.decimals, coll) < dust;
    }

    /// @dev Called after the seize is computed but before it happens. A liquidation that leaves debt must not
    ///      leave that debt, or the collateral left in the seized market, worth less than half the dust threshold.
    function _checkDustLeftover(
        Market storage cm,
        address debtAsset,
        address collateralAsset,
        address borrower,
        uint256 debtLeft,
        uint256 sharesSeized
    ) internal view {
        uint256 minLeft = dustThresholdUsd / 2;
        if (minLeft == 0 || debtLeft == 0) return;
        // All of this collateral taken: what is left is either backed by other collateral or written off as bad
        // debt at the end of liquidate(), so it can't become a stuck dust position.
        uint256 sharesLeft = cm.alToken.balanceOf(borrower) - sharesSeized;
        if (sharesLeft == 0) return;
        if (_usd(debtAsset, _markets[debtAsset].decimals, debtLeft) < minLeft) revert DustLeftover();
        uint256 collLeft = _toAssets(cm, _totalSupplied(cm), sharesLeft, Math.Rounding.Floor);
        if (_usd(collateralAsset, cm.decimals, collLeft) < minLeft) revert DustLeftover();
    }

    function _validateConfig(AssetConfig calldata c) internal pure {
        if (c.liquidationThreshold > BPS || c.ltv > c.liquidationThreshold) revert InvalidConfig();
        if (c.ltv != 0 && c.ltv == c.liquidationThreshold) revert InvalidConfig();
        if (c.liquidationBonus > MAX_LIQUIDATION_BONUS_BPS) revert InvalidConfig();
        if (c.reserveFactor > MAX_RESERVE_FACTOR_BPS) revert InvalidConfig();
        // Seizing threshold * (1 + bonus) must stay under 100%, or liquidations would worsen HF.
        if (uint256(c.liquidationThreshold) * (BPS + c.liquidationBonus) / BPS >= BPS) revert InvalidConfig();
    }
}
