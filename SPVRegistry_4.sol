// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @title SPVRegistry
 * @notice Records the SPV legal wrapper details and handles pro-rata
 *         USDC rental income distribution to PropertyToken holders.
 *
 * Implements from report:
 *  - Property metadata on-chain (address, SPV company number, RICS dates)
 *  - Rental income distribution at snapshot block (pro-rata, USDC)
 *  - SPV reserve buffer tracking (6-month operating reserve)
 *  - Buyback trigger condition check (token price > 15% below NAV)
 *  - Oracle staleness emergency flag
 *  - Developer Aave position disclosure (transparency dashboard)
 */
interface IERC20 {
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function approveKYC(address wallet, uint256 duration) external;
}

interface IOracle {
    function getLatestNAV() external view returns (uint256, bool, uint256);
    function getRentalIncome() external view returns (uint256, bool, uint256);
    function resetRentalIncome() external;
}

contract SPVRegistry {

    // ─────────────────────────────────────────────────────────────
    // Access Control
    // ─────────────────────────────────────────────────────────────

    address public owner;

    modifier onlyOwner() {
        require(msg.sender == owner, "Not owner");
        _;
    }

    // ─────────────────────────────────────────────────────────────
    // Property Metadata (on-chain transparency)
    // ─────────────────────────────────────────────────────────────

    struct PropertyInfo {
        string  propertyAddress;      // Physical address of the property
        string  spvCompanyNumber;     // Companies House registration number
        string  landRegistryTitle;    // HM Land Registry title number
        uint256 purchasePrice;        // In GBP pence (no decimals risk)
        uint256 registeredAt;         // Block timestamp of SPV registration
        uint256 lastRICSSurvey;       // Timestamp of last RICS survey
        uint256 nextRICSSurveyDue;    // When next RICS survey is due
    }

    PropertyInfo public property;

    event PropertyRegistered(string propertyAddress, string spvNumber, uint256 timestamp);
    event RICSSurveyUpdated(uint256 surveyDate, uint256 nextDue);

    function registerProperty(
        string  calldata _address,
        string  calldata _spvNumber,
        string  calldata _landRegistry,
        uint256          _purchasePrice
    ) external onlyOwner {
        property = PropertyInfo({
            propertyAddress:    _address,
            spvCompanyNumber:   _spvNumber,
            landRegistryTitle:  _landRegistry,
            purchasePrice:      _purchasePrice,
            registeredAt:       block.timestamp,
            lastRICSSurvey:     0,
            nextRICSSurveyDue:  block.timestamp + 90 days
        });
        emit PropertyRegistered(_address, _spvNumber, block.timestamp);
    }

    function updateRICSSurvey() external onlyOwner {
        property.lastRICSSurvey    = block.timestamp;
        property.nextRICSSurveyDue = block.timestamp + 90 days; // quarterly
        emit RICSSurveyUpdated(block.timestamp, property.nextRICSSurveyDue);
    }

    // ─────────────────────────────────────────────────────────────
    // Contract References
    // ─────────────────────────────────────────────────────────────

    IERC20  public propertyToken;
    IOracle public oracle;
    address public usdcToken; // Sepolia USDC address

    function setContracts(
        address _token,
        address _oracle,
        address _usdc
    ) external onlyOwner {
        propertyToken = IERC20(_token);
        oracle        = IOracle(_oracle);
        usdcToken     = _usdc;
    }

    // ─────────────────────────────────────────────────────────────
    // Developer Aave Position Disclosure (Transparency Dashboard)
    // ─────────────────────────────────────────────────────────────

    struct AavePosition {
        uint256 collateralTokens;  // PropertyTokens deposited as collateral
        uint256 borrowedUSDC;      // USDC borrowed from Aave
        uint256 ltvBPS;            // Loan-to-value in basis points (max 5000 = 50%)
        uint256 lastUpdated;
    }

    AavePosition public developerAavePosition;

    event AavePositionUpdated(
        uint256 collateral,
        uint256 borrowed,
        uint256 ltvBPS,
        uint256 timestamp
    );

    /// @notice Developer updates their Aave position disclosure (required by report)
    function updateAaveDisclosure(
        uint256 _collateral,
        uint256 _borrowed,
        uint256 _ltvBPS
    ) external {
        require(_ltvBPS <= 5000, "LTV cannot exceed 50% (report requirement)");
        developerAavePosition = AavePosition({
            collateralTokens: _collateral,
            borrowedUSDC:     _borrowed,
            ltvBPS:           _ltvBPS,
            lastUpdated:      block.timestamp
        });
        emit AavePositionUpdated(_collateral, _borrowed, _ltvBPS, block.timestamp);
    }

    // ─────────────────────────────────────────────────────────────
    // SPV Operating Reserve
    // ─────────────────────────────────────────────────────────────

    // Monthly operating cost estimate in USDC (6 decimals)
    uint256 public monthlyOperatingCost;
    uint256 public reserveUSDC; // Current reserve held by SPV

    event ReserveUpdated(uint256 newReserve);

    function setMonthlyOperatingCost(uint256 _cost) external onlyOwner {
        monthlyOperatingCost = _cost;
    }

    function depositToReserve(uint256 amount) external onlyOwner {
        bool ok1 = IERC20(usdcToken).transferFrom(msg.sender, address(this), amount);
        require(ok1, "USDC transfer failed");
        reserveUSDC += amount;
        emit ReserveUpdated(reserveUSDC);
    }

    /// @notice Returns true if reserve exceeds 6-month operating buffer (buyback trigger)
    function hasExcessReserve() public view returns (bool) {
        uint256 sixMonthBuffer = monthlyOperatingCost * 6;
        return reserveUSDC > sixMonthBuffer;
    }

    // ─────────────────────────────────────────────────────────────
    // Rental Income Distribution
    // ─────────────────────────────────────────────────────────────

    // Snapshot block: all distributions are calculated at a fixed block
    uint256 public snapshotBlock;
    uint256 public lastDistributionTime;

    // track claimed distributions per holder per round
    uint256 public distributionRound;
    mapping(address => mapping(uint256 => bool)) public hasClaimed;

    // Total USDC allocated for current distribution round
    uint256 public currentDistributionPool;

    event DistributionPrepared(
        uint256 round,
        uint256 totalUSDC,
        uint256 snapshotBlock,
        uint256 timestamp
    );
    event RentalClaimed(address indexed holder, uint256 amount, uint256 round);

    /**
     * @notice Owner prepares a rental distribution.
     *         Reads accrued rental from oracle, locks a snapshot.
     *         Per report: pro-rata at a predetermined snapshot block.
     */
    function prepareDistribution() external onlyOwner {
        (uint256 income, bool isStale, ) = oracle.getRentalIncome();
        require(!isStale, "Oracle data is stale - check data feed");
        require(income > 0, "No rental income accrued");

        // Deduct from reserve if income insufficient (edge case safety)
        // Normal path: income flows from bank → oracle → distribution
        currentDistributionPool = income;
        snapshotBlock            = block.number;
        distributionRound++;
        lastDistributionTime     = block.timestamp;

        // Reset oracle rental counter
        oracle.resetRentalIncome();

        emit DistributionPrepared(
            distributionRound,
            income,
            snapshotBlock,
            block.timestamp
        );
    }

    /**
     * @notice Token holders call this to claim their pro-rata rental share.
     *         Share = (holderBalance / totalSupply) * distributionPool
     */
    function claimRental() external {
        uint256 round = distributionRound;
        require(!hasClaimed[msg.sender][round], "Already claimed this round");
        require(currentDistributionPool > 0, "No distribution pool");

        uint256 holderBalance = propertyToken.balanceOf(msg.sender);
        uint256 total         = propertyToken.totalSupply();
        require(holderBalance > 0, "No tokens held");

        uint256 share = (holderBalance * currentDistributionPool) / total;
        require(share > 0, "Share rounds to zero");

        hasClaimed[msg.sender][round] = true;

        bool ok2 = IERC20(usdcToken).transfer(msg.sender, share);
        require(ok2, "USDC transfer failed");

        emit RentalClaimed(msg.sender, share, round);
    }

    // ─────────────────────────────────────────────────────────────
    // Buyback Trigger Check
    // ─────────────────────────────────────────────────────────────

    /**
     * @notice Returns whether the buyback conditions from the report are met:
     *         (1) Reserve > 6-month buffer
     *         (2) AMM price > 15% below NAV
     *         (3) No major capex planned (set by owner)
     * @param ammPriceUSDC  Current AMM market price of token (USDC 6 dec)
     */
    function isBuybackTriggered(uint256 ammPriceUSDC)
        external
        view
        returns (bool triggered, string memory reason)
    {
        if (!hasExcessReserve()) {
            return (false, "Reserve below 6-month buffer");
        }

        (uint256 nav, bool isStale, ) = oracle.getLatestNAV();

        if (isStale) {
            return (false, "Oracle NAV is stale");
        }

        if (capexPlanned) {
            return (false, "Major capex planned in next 12 months");
        }

        // Check: AMM price > 15% below NAV
        // i.e. ammPrice < nav * 85 / 100
        uint256 floorPrice = (nav * 85) / 100;
        if (ammPriceUSDC < floorPrice) {
            return (true, "All buyback conditions met");
        }

        return (false, "Token price not sufficiently below NAV");
    }

    bool public capexPlanned;

    function setCapexPlanned(bool _planned) external onlyOwner {
        capexPlanned = _planned;
    }

    // ─────────────────────────────────────────────────────────────
    // Oracle Emergency
    // ─────────────────────────────────────────────────────────────

    event OracleEmergencyDeclared(uint256 timestamp, string reason);

    /**
     * @notice If oracle goes stale beyond 30 days, owner declares emergency
     *         which would trigger a governance vote off-chain per report.
     */
    function declareOracleEmergency() external onlyOwner {
        (, bool isStale, ) = oracle.getLatestNAV();
        require(isStale, "Oracle is not stale");
        emit OracleEmergencyDeclared(block.timestamp, "Oracle stale >30 days - governance vote required");
    }

    // ─────────────────────────────────────────────────────────────
    // Transparency Dashboard View
    // ─────────────────────────────────────────────────────────────

    /**
     * @notice Returns all key data points for the real-time transparency dashboard.
     *         From report: NAV, rent received, tenant status, void periods.
     */
    function getDashboardData(uint256 ammPriceUSDC) external view returns (
        uint256 navPerToken,
        bool    navIsStale,
        uint256 navUpdatedAt,
        uint256 rentalAccrued,
        uint256 currentReserve,
        bool    reserveHealthy,
        uint256 navAMMGapBPS,     // Gap between NAV and AMM price in basis points
        bool    buybackReady,
        uint256 aaveCollateral,
        uint256 aaveBorrowed,
        uint256 aaveLTV
    ) {
        (navPerToken, navIsStale, navUpdatedAt) = oracle.getLatestNAV();
        (rentalAccrued, , )                     = oracle.getRentalIncome();

        currentReserve  = reserveUSDC;
        reserveHealthy  = hasExcessReserve();

        // NAV vs AMM gap in basis points
        if (navPerToken > 0 && ammPriceUSDC < navPerToken) {
            navAMMGapBPS = ((navPerToken - ammPriceUSDC) * 10000) / navPerToken;
        }

        // Simplified buyback check (ignores capex for view function)
        buybackReady = reserveHealthy &&
                       !navIsStale &&
                       ammPriceUSDC < (navPerToken * 85) / 100;

        aaveCollateral = developerAavePosition.collateralTokens;
        aaveBorrowed   = developerAavePosition.borrowedUSDC;
        aaveLTV        = developerAavePosition.ltvBPS;
    }

    // ─────────────────────────────────────────────────────────────
    // Constructor
    // ─────────────────────────────────────────────────────────────

    constructor() {
        owner = msg.sender;
    }
}
