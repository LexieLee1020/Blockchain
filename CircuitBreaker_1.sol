// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @title CircuitBreaker
 * @notice System A from the report: Transparency + Slow Circuit Breaker
 *
 * From report:
 *  "Slowed trading rather than a full freeze means price discovery
 *   continues at a reduced pace, the Aave oracle remains functional
 *   and avoids triggering erroneous liquidations, and retail investors
 *   feel informed rather than trapped."
 *
 * How it works:
 *  - Owner (SPV) feeds the current AMM price and NAV periodically
 *  - If AMM price drops >15% below NAV: circuit breaker activates (SLOW mode)
 *  - In SLOW mode: each wallet can only transfer X% of their balance per hour
 *  - Circuit breaker deactivates automatically when price recovers
 *  - A full PAUSE (for extreme events) requires governance vote
 */
interface IOracle {
    function getLatestNAV() external view returns (uint256, bool, uint256);
}

contract CircuitBreaker {

    // ─────────────────────────────────────────────────────────────
    // State
    // ─────────────────────────────────────────────────────────────

    address public owner;
    IOracle public oracle;

    // The PropertyToken contract address (transfers routed through here)
    address public propertyToken;

    // ─────────────────────────────────────────────────────────────
    // Circuit Breaker Status
    // ─────────────────────────────────────────────────────────────

    enum Status { NORMAL, SLOW, PAUSED }
    Status public status;

    // Threshold: activate slow mode when AMM price is X% below NAV
    uint256 public slowModeThresholdBPS = 1500; // 15%

    // Threshold: activate pause when AMM price is X% below NAV (extreme)
    uint256 public pauseThresholdBPS = 4000; // 40% (requires governance)

    // In SLOW mode: max % of balance transferable per hour per wallet
    uint256 public slowModeCapBPS = 500; // 5% per hour

    uint256 public constant HOUR = 1 hours;

    // Per-wallet hourly transfer tracking in SLOW mode
    mapping(address => uint256) public lastSlowWindowStart;
    mapping(address => uint256) public transferredThisWindow;

    // ─────────────────────────────────────────────────────────────
    // Events
    // ─────────────────────────────────────────────────────────────

    event CircuitBreakerActivated(Status newStatus, uint256 ammPrice, uint256 nav, uint256 gapBPS);
    event CircuitBreakerDeactivated(uint256 ammPrice, uint256 nav);
    event PauseVoteRequired(uint256 ammPrice, uint256 nav, uint256 gapBPS);
    event StatusUpdated(Status oldStatus, Status newStatus);

    // ─────────────────────────────────────────────────────────────
    // Access Control
    // ─────────────────────────────────────────────────────────────

    modifier onlyOwner() {
        require(msg.sender == owner, "Not owner");
        _;
    }

    modifier onlyToken() {
        require(msg.sender == propertyToken, "Only token contract");
        _;
    }

    constructor(address _oracle) {
        owner  = msg.sender;
        oracle = IOracle(_oracle);
        status = Status.NORMAL;
    }

    function setPropertyToken(address _token) external onlyOwner {
        propertyToken = _token;
    }

    // ─────────────────────────────────────────────────────────────
    // Price Feed & Status Update
    // ─────────────────────────────────────────────────────────────

    uint256 public lastAMMPrice;
    uint256 public lastPriceUpdate;

    /**
     * @notice Owner (or a keeper bot) feeds the current AMM price.
     *         Circuit breaker status updates automatically.
     * @param ammPrice Current Uniswap pool price (USDC 6 dec)
     */
    function updateAMMPrice(uint256 ammPrice) external onlyOwner {
        lastAMMPrice    = ammPrice;
        lastPriceUpdate = block.timestamp;

        (uint256 nav, bool isStale, ) = oracle.getLatestNAV();

        if (isStale) {
            // Don't change status on stale data
            return;
        }

        Status oldStatus = status;

        if (nav == 0 || ammPrice >= nav) {
            // Price at or above NAV — all clear
            if (status != Status.NORMAL) {
                status = Status.NORMAL;
                emit CircuitBreakerDeactivated(ammPrice, nav);
            }
            return;
        }

        uint256 gapBPS = ((nav - ammPrice) * 10000) / nav;

        if (gapBPS >= pauseThresholdBPS) {
            // Extreme drop — emit alert, governance vote needed for full pause
            emit PauseVoteRequired(ammPrice, nav, gapBPS);
            // Don't auto-pause — report says governance vote required
        } else if (gapBPS >= slowModeThresholdBPS) {
            // 15% drop — activate slow mode
            if (status == Status.NORMAL) {
                status = Status.SLOW;
                emit CircuitBreakerActivated(Status.SLOW, ammPrice, nav, gapBPS);
            }
        } else {
            // Price recovering — return to normal
            if (status == Status.SLOW) {
                status = Status.NORMAL;
                emit CircuitBreakerDeactivated(ammPrice, nav);
            }
        }

        if (oldStatus != status) {
            emit StatusUpdated(oldStatus, status);
        }
    }

    /**
     * @notice Governance-approved full pause (requires off-chain vote result)
     */
    function activatePause() external onlyOwner {
        Status old = status;
        status = Status.PAUSED;
        emit StatusUpdated(old, Status.PAUSED);
    }

    function deactivatePause() external onlyOwner {
        require(status == Status.PAUSED, "Not paused");
        status = Status.NORMAL;
        emit StatusUpdated(Status.PAUSED, Status.NORMAL);
    }

    // ─────────────────────────────────────────────────────────────
    // Transfer Gate (called by PropertyToken before every transfer)
    // ─────────────────────────────────────────────────────────────

    /**
     * @notice Check whether a transfer is permitted under circuit breaker rules.
     *         PropertyToken should call this before executing any transfer.
     * @param from          Sender address
     * @param amount        Transfer amount
     * @param senderBalance Sender's current balance
     * @return allowed      Whether the transfer is allowed
     * @return reason       Human-readable reason if blocked
     */
    function checkTransfer(
        address from,
        uint256 amount,
        uint256 senderBalance
    ) external returns (bool allowed, string memory reason) {

        if (status == Status.PAUSED) {
            return (false, "Trading paused by governance vote");
        }

        if (status == Status.NORMAL) {
            return (true, "");
        }

        // SLOW mode: enforce per-wallet hourly cap
        uint256 windowStart = lastSlowWindowStart[from];
        uint256 alreadySent = transferredThisWindow[from];

        // Reset window if an hour has passed
        if (block.timestamp >= windowStart + HOUR) {
            lastSlowWindowStart[from]   = block.timestamp;
            transferredThisWindow[from] = 0;
            alreadySent                  = 0;
        }

        uint256 maxThisWindow = (senderBalance * slowModeCapBPS) / 10000;

        if (alreadySent + amount > maxThisWindow) {
            return (false, "Circuit breaker: hourly transfer limit reached (slow mode)");
        }

        transferredThisWindow[from] += amount;
        return (true, "");
    }

    // ─────────────────────────────────────────────────────────────
    // View
    // ─────────────────────────────────────────────────────────────

    /**
     * @notice Returns full circuit breaker state for the transparency dashboard.
     */
    function getStatus() external view returns (
        Status  currentStatus,
        uint256 ammPrice,
        uint256 navPerToken,
        uint256 gapBPS,
        bool    navIsStale
    ) {
        currentStatus = status;
        ammPrice      = lastAMMPrice;

        (navPerToken, navIsStale, ) = oracle.getLatestNAV();

        if (navPerToken > 0 && ammPrice < navPerToken) {
            gapBPS = ((navPerToken - ammPrice) * 10000) / navPerToken;
        }
    }

    // ─────────────────────────────────────────────────────────────
    // Admin
    // ─────────────────────────────────────────────────────────────

    function setThresholds(
        uint256 _slowBPS,
        uint256 _pauseBPS,
        uint256 _capBPS
    ) external onlyOwner {
        require(_slowBPS < _pauseBPS, "Slow threshold must be less than pause");
        slowModeThresholdBPS = _slowBPS;
        pauseThresholdBPS    = _pauseBPS;
        slowModeCapBPS       = _capBPS;
    }
}
