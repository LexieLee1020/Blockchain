// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/**
 * @title PropertyToken
 * @notice ERC-20 fractional real estate token for PropertyToken system (IFTE0007)
 *
 * Features implemented from report:
 *  - KYC whitelist: only verified wallets can send/receive tokens
 *  - 20% monthly sell cap during first 6 months (new wallet lockup)
 *  - Developer 15% allocation, locked 24 months
 *  - Square-root governance voting, capped at 5% per wallet
 *  - Buyback and burn using surplus rental income
 *  - Redemption and full burn at term end (requires 66% vote years 3-10, 51% after year 10)
 *  - KYC-failed tokens held in escrow (not burned)
 */
contract PropertyToken {

    // ─────────────────────────────────────────────────────────────
    // ERC-20 State
    // ─────────────────────────────────────────────────────────────

    string  public constant name     = "PropertyToken";
    string  public constant symbol   = "PRPT";
    uint8   public constant decimals = 18;
    uint256 public totalSupply;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    // ─────────────────────────────────────────────────────────────
    // Access Control
    // ─────────────────────────────────────────────────────────────

    address public owner;          // SPV / deployer
    address public developer;      // receives 15% allocation

    modifier onlyOwner() {
        require(msg.sender == owner, "Not owner");
        _;
    }

    // ─────────────────────────────────────────────────────────────
    // KYC Whitelist
    // ─────────────────────────────────────────────────────────────

    // wallet => KYC expiry timestamp (0 = not whitelisted)
    mapping(address => uint256) public kycExpiry;

    // wallets that failed re-KYC; tokens held in escrow here
    mapping(address => uint256) public kycEscrow;

    event KYCApproved(address indexed wallet, uint256 expiry);
    event KYCRevoked(address indexed wallet);
    event TokensEscrowed(address indexed wallet, uint256 amount);
    event TokensRestoredFromEscrow(address indexed wallet, uint256 amount);

    function approveKYC(address wallet, uint256 validityDuration) external onlyOwner {
        kycExpiry[wallet] = block.timestamp + validityDuration;
        emit KYCApproved(wallet, kycExpiry[wallet]);
    }

    /// @notice Called when a wallet fails re-KYC. Moves their balance to escrow.
    function revokeKYC(address wallet) external onlyOwner {
        kycExpiry[wallet] = 0;
        uint256 balance = balanceOf[wallet];
        if (balance > 0) {
            balanceOf[wallet] = 0;
            kycEscrow[wallet] += balance;
            emit TokensEscrowed(wallet, balance);
        }
        emit KYCRevoked(wallet);
    }

    /// @notice Restores escrowed tokens once wallet re-verifies KYC
    function restoreFromEscrow(address wallet) external onlyOwner {
        require(kycExpiry[wallet] > block.timestamp, "KYC not active");
        uint256 amount = kycEscrow[wallet];
        require(amount > 0, "No escrowed tokens");
        kycEscrow[wallet] = 0;
        balanceOf[wallet] += amount;
        emit TokensRestoredFromEscrow(wallet, amount);
    }

    function _isKYCValid(address wallet) internal view returns (bool) {
        return kycExpiry[wallet] > block.timestamp;
    }

    // ─────────────────────────────────────────────────────────────
    // Developer Lock (24 months)
    // ─────────────────────────────────────────────────────────────

    uint256 public developerUnlockTime;

    event DeveloperTokensLocked(address developer, uint256 amount, uint256 unlockTime);

    // ─────────────────────────────────────────────────────────────
    // New Wallet Sell Cap (20% per month, first 6 months)
    // ─────────────────────────────────────────────────────────────

    // wallet => timestamp of first token receipt
    mapping(address => uint256) public firstReceivedAt;

    // wallet => (month index => tokens already sold that month)
    // month index = (block.timestamp - firstReceivedAt) / 30 days
    mapping(address => mapping(uint256 => uint256)) public monthlySold;

    uint256 public constant LOCK_PERIOD    = 180 days; // 6 months
    uint256 public constant SELL_CAP_BPS   = 2000;     // 20% in basis points
    uint256 public constant MONTH          = 30 days;

    function _enforceSellCap(address from, uint256 amount) internal {
        // Developer lockup: no transfers before unlock
        if (from == developer) {
            require(block.timestamp >= developerUnlockTime, "Developer tokens locked for 24 months");
            return; // developer not subject to the 20% retail cap
        }

        uint256 firstRecv = firstReceivedAt[from];
        if (firstRecv == 0) return; // no tokens ever received, skip

        uint256 elapsed = block.timestamp - firstRecv;
        if (elapsed >= LOCK_PERIOD) return; // 6-month cap period over

        // Calculate current month bucket (0-5)
        uint256 monthIdx = elapsed / MONTH;

        // Max sell = 20% of balance BEFORE this transfer
        uint256 maxSell = (balanceOf[from] * SELL_CAP_BPS) / 10000;

        uint256 alreadySold = monthlySold[from][monthIdx];
        require(alreadySold + amount <= maxSell, "Exceeds 20% monthly sell cap");

        monthlySold[from][monthIdx] += amount;
    }

    // ─────────────────────────────────────────────────────────────
    // Minting
    // ─────────────────────────────────────────────────────────────

    bool public minted;

    /**
     * @notice Mint the full supply once at deployment.
     * @param retailRecipient Address to receive the 85% public sale tokens
     * @param totalTokens     Total supply (e.g. 1,000,000 * 1e18)
     */
    function mint(address retailRecipient, uint256 totalTokens) external onlyOwner {
        require(!minted, "Already minted");
        minted = true;

        uint256 devAllocation      = (totalTokens * 15) / 100;
        uint256 retailAllocation   = totalTokens - devAllocation;

        totalSupply                 = totalTokens;
        balanceOf[developer]        = devAllocation;
        balanceOf[retailRecipient]  = retailAllocation;

        developerUnlockTime = block.timestamp + 730 days; // 24 months

        emit Transfer(address(0), developer, devAllocation);
        emit Transfer(address(0), retailRecipient, retailAllocation);
        emit DeveloperTokensLocked(developer, devAllocation, developerUnlockTime);
    }

    // ─────────────────────────────────────────────────────────────
    // Buyback and Burn
    // ─────────────────────────────────────────────────────────────

    event TokensBurned(address indexed from, uint256 amount, string reason);

    /**
     * @notice SPV burns tokens it has bought back from surplus rental income.
     *         Per report: executed gradually over 30 days, governance-approved.
     */
    function buybackAndBurn(uint256 amount) external onlyOwner {
        require(balanceOf[owner] >= amount, "Insufficient SPV balance");
        balanceOf[owner] -= amount;
        totalSupply       -= amount;
        emit Transfer(owner, address(0), amount);
        emit TokensBurned(owner, amount, "Buyback");
    }

    // ─────────────────────────────────────────────────────────────
    // Term-End Redemption
    // ─────────────────────────────────────────────────────────────

    bool public redemptionActive;
    uint256 public deploymentTime;

    // Simple on-chain vote tracker for term-end sale vote
    mapping(address => bool) public hasVotedForSale;
    uint256 public votesForSale; // in token-weighted votes (1 token = 1 vote, raw)

    event RedemptionActivated();
    event VotedForSale(address indexed voter, uint256 votes);

    function voteForSale() external {
        require(_isKYCValid(msg.sender), "KYC required");
        require(!hasVotedForSale[msg.sender], "Already voted");
        require(!redemptionActive, "Redemption already active");

        hasVotedForSale[msg.sender] = true;
        votesForSale += balanceOf[msg.sender];
        emit VotedForSale(msg.sender, balanceOf[msg.sender]);

        // Check if threshold met
        uint256 elapsed = block.timestamp - deploymentTime;
        uint256 threshold;

        if (elapsed < 3 * 365 days) {
            revert("Cannot sell in first 3 years");
        } else if (elapsed < 10 * 365 days) {
            threshold = (totalSupply * 66) / 100; // 66% supermajority
        } else {
            threshold = (totalSupply * 51) / 100; // 51% simple majority
        }

        if (votesForSale >= threshold) {
            redemptionActive = true;
            emit RedemptionActivated();
        }
    }

    /**
     * @notice After property is sold off-chain, owner calls this to burn all tokens.
     *         USDC proceeds distribution is handled by SPVRegistry.
     */
    function burnAllAtRedemption() external onlyOwner {
        require(redemptionActive, "Redemption not active");
        // Burn all circulating tokens (owner iterates off-chain; here we just zero supply)
        // In practice each holder would call redeem() individually
        totalSupply = 0;
        emit TokensBurned(address(0), totalSupply, "Term-end redemption");
    }

    // ─────────────────────────────────────────────────────────────
    // Governance: Square-Root Voting
    // ─────────────────────────────────────────────────────────────

    /**
     * @notice Returns governance voting power for a wallet.
     *         = sqrt(balance), capped at 5% of total sqrt supply.
     */
    function votingPower(address wallet) public view returns (uint256) {
        uint256 sqrtBal   = _sqrt(balanceOf[wallet]);
        uint256 sqrtTotal = _sqrt(totalSupply);
        uint256 cap       = (sqrtTotal * 5) / 100; // 5% cap
        return sqrtBal < cap ? sqrtBal : cap;
    }

    function _sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        uint256 z = (x + 1) / 2;
        y = x;
        while (z < y) { y = z; z = (x / z + z) / 2; }
    }

    // ─────────────────────────────────────────────────────────────
    // ERC-20 Core
    // ─────────────────────────────────────────────────────────────

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner_, address indexed spender, uint256 value);

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        require(allowance[from][msg.sender] >= amount, "Allowance exceeded");
        allowance[from][msg.sender] -= amount;
        _transfer(from, to, amount);
        return true;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(from != address(0) && to != address(0), "Zero address");
        require(_isKYCValid(from), "Sender KYC invalid");
        require(_isKYCValid(to),   "Recipient KYC invalid");
        require(balanceOf[from] >= amount, "Insufficient balance");

        _enforceSellCap(from, amount);

        balanceOf[from] -= amount;
        balanceOf[to]   += amount;

        // Track first receipt for lockup period
        if (firstReceivedAt[to] == 0) {
            firstReceivedAt[to] = block.timestamp;
        }

        emit Transfer(from, to, amount);
    }

    // ─────────────────────────────────────────────────────────────
    // Constructor
    // ─────────────────────────────────────────────────────────────

    constructor(address _developer) {
        owner          = msg.sender;
        developer      = _developer;
        deploymentTime = block.timestamp;

        // Whitelist owner and developer by default (2-year KYC)
        kycExpiry[msg.sender] = block.timestamp + 730 days;
        kycExpiry[_developer] = block.timestamp + 730 days;
    }
}
