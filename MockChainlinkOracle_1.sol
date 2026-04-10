// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @title MockChainlinkOracle
 * @notice Simulates a Chainlink price feed for Sepolia testnet.
 *
 * On mainnet you would use a real Chainlink AggregatorV3Interface.
 * On Sepolia this mock lets you:
 *   - Set and update NAV per token (in USDC, 6 decimals)
 *   - Set and update rental income accrued (in USDC, 6 decimals)
 *   - Simulate the RICS quarterly survey anchor reset
 *   - Enforce the 30-day stale-data fallback from the report
 *
 * The SPVRegistry reads from this contract.
 */
contract MockChainlinkOracle {

    // ─────────────────────────────────────────────────────────────
    // State
    // ─────────────────────────────────────────────────────────────

    address public owner;

    // NAV per token in USDC (6 decimals, e.g. 1000000 = $1.00)
    uint256 public navPerToken;
    uint256 public navUpdatedAt;

    // Rental income accrued since last distribution (USDC 6 decimals)
    uint256 public rentalIncomeAccrued;
    uint256 public rentalUpdatedAt;

    // RICS survey anchor: set quarterly by a human surveyor
    uint256 public ricsAnchorNAV;
    uint256 public ricsAnchorSetAt;

    // Interest rate feed (basis points, e.g. 525 = 5.25%)
    uint256 public interestRateBPS;

    // Staleness threshold from report: 30 days before governance emergency
    uint256 public constant STALE_THRESHOLD = 30 days;

    // ─────────────────────────────────────────────────────────────
    // Events
    // ─────────────────────────────────────────────────────────────

    event NAVUpdated(uint256 newNAV, uint256 timestamp);
    event RentalIncomeUpdated(uint256 amount, uint256 timestamp);
    event RICSAnchorSet(uint256 anchorNAV, uint256 timestamp);
    event InterestRateUpdated(uint256 rateBPS, uint256 timestamp);
    event RentalDistributed(uint256 amount, uint256 timestamp);

    // ─────────────────────────────────────────────────────────────
    // Access Control
    // ─────────────────────────────────────────────────────────────

    modifier onlyOwner() {
        require(msg.sender == owner, "Not owner");
        _;
    }

    constructor() {
        owner = msg.sender;
        // Set sensible defaults for demo
        navPerToken       = 1_000_000; // $1.00 per token (USDC 6 dec)
        navUpdatedAt      = block.timestamp;
        interestRateBPS   = 525;       // 5.25% base rate
    }

    // ─────────────────────────────────────────────────────────────
    // Update Functions (called by oracle node / admin)
    // ─────────────────────────────────────────────────────────────

    /// @notice Update automated NAV (weekly AVM update from report)
    function updateNAV(uint256 _navPerToken) external onlyOwner {
        navPerToken   = _navPerToken;
        navUpdatedAt  = block.timestamp;
        emit NAVUpdated(_navPerToken, block.timestamp);
    }

    /// @notice Deposit rental income reading (monthly bank API feed)
    function updateRentalIncome(uint256 _amount) external onlyOwner {
        rentalIncomeAccrued += _amount;
        rentalUpdatedAt      = block.timestamp;
        emit RentalIncomeUpdated(_amount, block.timestamp);
    }

    /// @notice RICS quarterly survey anchor — resets AVM drift
    function setRICSAnchor(uint256 _anchorNAV) external onlyOwner {
        ricsAnchorNAV   = _anchorNAV;
        ricsAnchorSetAt = block.timestamp;
        // RICS anchor overrides automated NAV
        navPerToken     = _anchorNAV;
        navUpdatedAt    = block.timestamp;
        emit RICSAnchorSet(_anchorNAV, block.timestamp);
    }

    /// @notice Update interest rate feed (real-time Chainlink on mainnet)
    function updateInterestRate(uint256 _rateBPS) external onlyOwner {
        interestRateBPS = _rateBPS;
        emit InterestRateUpdated(_rateBPS, block.timestamp);
    }

    // ─────────────────────────────────────────────────────────────
    // Read Functions
    // ─────────────────────────────────────────────────────────────

    /**
     * @notice Returns current NAV and whether the data is stale.
     * @return nav         Current NAV per token (USDC 6 dec)
     * @return isStale     True if data is older than 30 days (governance emergency needed)
     * @return updatedAt   Timestamp of last NAV update
     */
    function getLatestNAV() external view returns (
        uint256 nav,
        bool    isStale,
        uint256 updatedAt
    ) {
        nav       = navPerToken;
        isStale   = (block.timestamp - navUpdatedAt) > STALE_THRESHOLD;
        updatedAt = navUpdatedAt;
    }

    /**
     * @notice Returns accrued rental income available for distribution.
     */
    function getRentalIncome() external view returns (
        uint256 amount,
        bool    isStale,
        uint256 updatedAt
    ) {
        amount    = rentalIncomeAccrued;
        isStale   = (block.timestamp - rentalUpdatedAt) > STALE_THRESHOLD;
        updatedAt = rentalUpdatedAt;
    }

    /**
     * @notice Called by SPVRegistry after distributing rental income.
     *         Resets the accrued amount to zero.
     */
    function resetRentalIncome() external onlyOwner {
        uint256 distributed = rentalIncomeAccrued;
        rentalIncomeAccrued = 0;
        emit RentalDistributed(distributed, block.timestamp);
    }
}
