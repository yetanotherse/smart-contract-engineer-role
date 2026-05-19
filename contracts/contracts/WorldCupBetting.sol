// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

interface IReputationSystem {
    function updateReputation(address user, bool correct) external;
    function getReputation(address user) external view returns (uint256);
}

/**
 * @title WorldCupBetting
 * @notice On-chain prediction market for World Cup match outcomes.
 *         Supports ETH and ERC20 collateral, AMM-based share pricing,
 *         a 2% platform fee on winning payouts, and a secondary position market.
 * @dev Inherits ReentrancyGuard (reentrancy protection on state-mutating transfers)
 *      and Ownable (fee withdrawal restricted to deployer).
 */
contract WorldCupBetting is ReentrancyGuard, Ownable {
    using SafeERC20 for IERC20;

    // -------------------------------------------------------------------------
    // Data types
    // -------------------------------------------------------------------------

    struct Market {
        uint256 id;
        string question;
        string description;
        string[] outcomes;
        uint256 resolutionTime;
        address arbitrator;
        address creator;
        uint256 createdAt;
        MarketStatus status;
        uint256 winningOutcome;
        address tokenAddress;
        uint256 totalVolume;
    }

    struct Bet {
        uint256 id;
        address bettor;
        uint256 marketId;
        uint256 outcomeIndex;
        uint256 amount;
        uint256 shares;
        uint256 timestamp;
        bool claimed;
    }

    enum MarketStatus {
        Open,
        Closed,
        Resolved,
        Cancelled
    }

    // -------------------------------------------------------------------------
    // Constants
    // -------------------------------------------------------------------------

    uint256 public constant PLATFORM_FEE = 2;
    uint256 public constant FEE_DENOMINATOR = 100;

    // -------------------------------------------------------------------------
    // State
    // -------------------------------------------------------------------------

    IReputationSystem public reputationSystem;
    uint256 public marketCount;
    uint256 public betCount;

    mapping(uint256 => Market) public markets;
    /// @dev outcomePools[marketId][outcomeIndex] = total ETH/ERC20 staked on that outcome
    mapping(uint256 => mapping(uint256 => uint256)) public outcomePools;
    /// @dev outcomeShares[marketId][outcomeIndex] = total shares issued for that outcome
    mapping(uint256 => mapping(uint256 => uint256)) public outcomeShares;
    mapping(uint256 => Bet) public bets;
    mapping(address => uint256[]) public userBets;
    mapping(uint256 => uint256[]) public marketBets;

    mapping(uint256 => bool) public positionsForSale;
    mapping(uint256 => uint256) public positionPrices;

    /// @dev collectedFees[address(0)] = ETH fees; collectedFees[tokenAddr] = ERC20 fees
    mapping(address => uint256) public collectedFees;

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    event MarketCreated(uint256 indexed marketId, address indexed creator, string question);
    event BetPlaced(uint256 indexed betId, uint256 indexed marketId, address indexed bettor, uint256 amount);
    event MarketResolved(uint256 indexed marketId, uint256 winningOutcome);
    event WinningsClaimed(uint256 indexed betId, address indexed claimer, uint256 amount);
    event PositionListed(uint256 indexed betId, uint256 price);
    event PositionSold(uint256 indexed betId, address seller, address buyer, uint256 price);
    event FeesWithdrawn(address indexed token, uint256 amount, address indexed to);

    // -------------------------------------------------------------------------
    // Constructor
    // -------------------------------------------------------------------------

    constructor(address _reputationSystem) Ownable(msg.sender) {
        require(_reputationSystem != address(0), "Invalid reputation system");
        reputationSystem = IReputationSystem(_reputationSystem);
    }

    // -------------------------------------------------------------------------
    // Market lifecycle
    // -------------------------------------------------------------------------

    /**
     * @notice Create a new prediction market.
     * @param _question        Human-readable question to resolve.
     * @param _description     Extended description / resolution criteria.
     * @param _outcomes        Array of outcome labels (min 2).
     * @param _resolutionTime  Unix timestamp after which the market may be resolved.
     * @param _arbitrator      Address authorised to call resolveMarket.
     * @param _tokenAddress    Collateral token (address(0) = native ETH).
     * @return New market ID.
     */
    function createMarket(
        string memory _question,
        string memory _description,
        string[] memory _outcomes,
        uint256 _resolutionTime,
        address _arbitrator,
        address _tokenAddress
    ) external returns (uint256) {
        require(_outcomes.length >= 2, "Need at least 2 outcomes");
        require(_resolutionTime > block.timestamp, "Resolution must be in future");
        require(_arbitrator != address(0), "Invalid arbitrator");

        marketCount++;

        Market storage newMarket = markets[marketCount];
        newMarket.id = marketCount;
        newMarket.question = _question;
        newMarket.description = _description;
        newMarket.outcomes = _outcomes;
        newMarket.resolutionTime = _resolutionTime;
        newMarket.arbitrator = _arbitrator;
        newMarket.creator = msg.sender;
        newMarket.createdAt = block.timestamp;
        newMarket.status = MarketStatus.Open;
        newMarket.tokenAddress = _tokenAddress;

        emit MarketCreated(marketCount, msg.sender, _question);
        return marketCount;
    }

    /**
     * @notice Place a bet on an outcome.
     * @param _marketId      Target market.
     * @param _outcomeIndex  Index into market.outcomes.
     * @param _amount        Collateral amount (ETH: must equal msg.value; ERC20: pulled via transferFrom).
     * @param _minShares     Minimum shares to receive — reverts with "Slippage exceeded" if unmet.
     * @return New bet ID.
     */
    function placeBet(
        uint256 _marketId,
        uint256 _outcomeIndex,
        uint256 _amount,
        uint256 _minShares
    ) external payable nonReentrant returns (uint256) {
        Market storage market = markets[_marketId];

        require(market.status == MarketStatus.Open, "Market not open");
        require(block.timestamp < market.resolutionTime, "Market closed");
        require(_outcomeIndex < market.outcomes.length, "Invalid outcome");
        require(_amount > 0, "Amount must be > 0");

        if (market.tokenAddress == address(0)) {
            require(msg.value == _amount, "Incorrect ETH amount");
        } else {
            IERC20(market.tokenAddress).safeTransferFrom(msg.sender, address(this), _amount);
        }

        uint256 shares = calculateShares(_marketId, _outcomeIndex, _amount);
        require(shares >= _minShares, "Slippage exceeded");

        betCount++;
        Bet storage bet = bets[betCount];
        bet.id = betCount;
        bet.bettor = msg.sender;
        bet.marketId = _marketId;
        bet.outcomeIndex = _outcomeIndex;
        bet.amount = _amount;
        bet.shares = shares;
        bet.timestamp = block.timestamp;

        outcomePools[_marketId][_outcomeIndex] += _amount;
        outcomeShares[_marketId][_outcomeIndex] += shares;
        market.totalVolume += _amount;

        userBets[msg.sender].push(betCount);
        marketBets[_marketId].push(betCount);

        emit BetPlaced(betCount, _marketId, msg.sender, _amount);
        return betCount;
    }

    /**
     * @notice Resolve a market. Only callable by the market's arbitrator at or after resolutionTime.
     * @param _marketId       Market to resolve.
     * @param _winningOutcome Index of the winning outcome.
     */
    function resolveMarket(uint256 _marketId, uint256 _winningOutcome) external {
        Market storage market = markets[_marketId];

        require(msg.sender == market.arbitrator, "Only arbitrator");
        require(market.status == MarketStatus.Open, "Market not open");
        require(block.timestamp >= market.resolutionTime, "Too early");
        require(_winningOutcome < market.outcomes.length, "Invalid outcome");

        market.status = MarketStatus.Resolved;
        market.winningOutcome = _winningOutcome;

        emit MarketResolved(_marketId, _winningOutcome);
    }

    /**
     * @notice Claim winnings (or record a losing claim for reputation).
     *         Winners receive a proportional share of the total pool minus the 2% platform fee.
     *         Losers receive nothing but still have their reputation updated.
     *         Reverts with "Already claimed" on a second call.
     * @param _betId Bet to settle.
     */
    function claimWinnings(uint256 _betId) external nonReentrant {
        Bet storage bet = bets[_betId];
        Market storage market = markets[bet.marketId];

        require(msg.sender == bet.bettor, "Not your bet");
        require(!bet.claimed, "Already claimed");
        require(market.status == MarketStatus.Resolved, "Market not resolved");

        // Set claimed before any external call (checks-effects-interactions)
        bet.claimed = true;

        if (bet.outcomeIndex == market.winningOutcome) {
            uint256 totalWinningShares = outcomeShares[bet.marketId][market.winningOutcome];
            uint256 totalPool = getTotalPool(bet.marketId);

            uint256 payout = (bet.shares * totalPool) / totalWinningShares;
            uint256 fee = (payout * PLATFORM_FEE) / FEE_DENOMINATOR;
            uint256 netPayout = payout - fee;

            collectedFees[market.tokenAddress] += fee;

            if (market.tokenAddress == address(0)) {
                (bool success, ) = payable(msg.sender).call{value: netPayout}("");
                require(success, "ETH transfer failed");
            } else {
                IERC20(market.tokenAddress).safeTransfer(msg.sender, netPayout);
            }

            // Reputation update after transfer — a broken reputation system must not block fund withdrawal
            try reputationSystem.updateReputation(msg.sender, true) {} catch {}

            emit WinningsClaimed(_betId, msg.sender, netPayout);
        } else {
            try reputationSystem.updateReputation(msg.sender, false) {} catch {}
        }
    }

    // -------------------------------------------------------------------------
    // Secondary market
    // -------------------------------------------------------------------------

    /**
     * @notice List a bet position for sale on the secondary market.
     * @param _betId  Bet to list (caller must be current bettor).
     * @param _price  Asking price in the market's collateral token.
     */
    function listPosition(uint256 _betId, uint256 _price) external {
        Bet storage bet = bets[_betId];
        require(msg.sender == bet.bettor, "Not your bet");
        require(!bet.claimed, "Bet already claimed");
        require(markets[bet.marketId].status == MarketStatus.Open, "Market not open");
        require(_price > 0, "Price must be > 0");

        positionsForSale[_betId] = true;
        positionPrices[_betId] = _price;

        emit PositionListed(_betId, _price);
    }

    /**
     * @notice Cancel a position listing.
     * @param _betId Bet to unlist (caller must be current bettor).
     */
    function cancelListing(uint256 _betId) external {
        Bet storage bet = bets[_betId];
        require(msg.sender == bet.bettor, "Not your bet");
        require(positionsForSale[_betId], "Not listed");

        positionsForSale[_betId] = false;
        positionPrices[_betId] = 0;

        emit PositionListed(_betId, 0);
    }

    /**
     * @notice Buy a listed position. Ownership of the bet transfers to the buyer.
     *         ETH markets: send ETH equal to the listing price (excess is refunded).
     *         ERC20 markets: approve this contract for the price before calling (no ETH).
     * @param _betId Position to purchase.
     */
    function buyPosition(uint256 _betId) external payable nonReentrant {
        require(positionsForSale[_betId], "Position not for sale");

        Bet storage bet = bets[_betId];
        Market storage market = markets[bet.marketId];
        address seller = bet.bettor;
        uint256 price = positionPrices[_betId];

        // Transfer ownership and clear listing before any external call
        bet.bettor = msg.sender;
        positionsForSale[_betId] = false;
        positionPrices[_betId] = 0;

        userBets[msg.sender].push(_betId);

        if (market.tokenAddress == address(0)) {
            require(msg.value >= price, "Insufficient ETH");
            (bool success, ) = payable(seller).call{value: price}("");
            require(success, "ETH transfer failed");

            if (msg.value > price) {
                (bool refundSuccess, ) = payable(msg.sender).call{value: msg.value - price}("");
                require(refundSuccess, "Refund failed");
            }
        } else {
            require(msg.value == 0, "Do not send ETH for ERC20 market");
            IERC20(market.tokenAddress).safeTransferFrom(msg.sender, seller, price);
        }

        emit PositionSold(_betId, seller, msg.sender, price);
    }

    // -------------------------------------------------------------------------
    // Fee management
    // -------------------------------------------------------------------------

    /**
     * @notice Withdraw accumulated platform fees. Owner only.
     * @param _tokenAddress Collateral token to withdraw (address(0) = ETH).
     */
    function withdrawFees(address _tokenAddress) external onlyOwner nonReentrant {
        uint256 fees = collectedFees[_tokenAddress];
        require(fees > 0, "No fees to withdraw");

        // Zero before transfer (checks-effects-interactions)
        collectedFees[_tokenAddress] = 0;

        if (_tokenAddress == address(0)) {
            (bool success, ) = payable(owner()).call{value: fees}("");
            require(success, "ETH transfer failed");
        } else {
            IERC20(_tokenAddress).safeTransfer(owner(), fees);
        }

        emit FeesWithdrawn(_tokenAddress, fees, owner());
    }

    /**
     * @notice Return the pending fee balance for a given collateral token.
     * @param _tokenAddress address(0) for ETH, token address for ERC20.
     */
    function getAvailableFees(address _tokenAddress) external view returns (uint256) {
        return collectedFees[_tokenAddress];
    }

    // -------------------------------------------------------------------------
    // AMM pricing helpers
    // -------------------------------------------------------------------------

    /**
     * @notice Calculate the shares minted for a given bet using a constant-product AMM formula.
     *         First bet on a pool seeds it at 100 shares per unit of collateral.
     * @param _marketId      Market to query.
     * @param _outcomeIndex  Outcome to query.
     * @param _amount        Amount of collateral being staked.
     * @return Shares that will be minted.
     */
    function calculateShares(
        uint256 _marketId,
        uint256 _outcomeIndex,
        uint256 _amount
    ) public view returns (uint256) {
        uint256 currentPool = outcomePools[_marketId][_outcomeIndex];
        if (currentPool == 0) return _amount * 100;

        uint256 totalPool = getTotalPool(_marketId);
        uint256 newPool = currentPool + _amount;

        return (_amount * 100 * totalPool) / (newPool * currentPool);
    }

    /**
     * @notice Implied probability of an outcome as a percentage (0–100).
     *         Returns 50 when no bets have been placed yet.
     * @param _marketId      Market to query.
     * @param _outcomeIndex  Outcome to query.
     * @return Price in percentage points.
     */
    function getPrice(uint256 _marketId, uint256 _outcomeIndex) public view returns (uint256) {
        uint256 pool = outcomePools[_marketId][_outcomeIndex];
        uint256 total = getTotalPool(_marketId);

        if (total == 0) return 50;
        return (pool * 100) / total;
    }

    /**
     * @notice Sum of all outcome pools for a market (= total collateral locked).
     * @param _marketId Market to query.
     */
    function getTotalPool(uint256 _marketId) public view returns (uint256) {
        Market storage market = markets[_marketId];
        uint256 total = 0;
        for (uint256 i = 0; i < market.outcomes.length; i++) {
            total += outcomePools[_marketId][i];
        }
        return total;
    }

    // -------------------------------------------------------------------------
    // Query helpers
    // -------------------------------------------------------------------------

    /// @notice All bet IDs placed by a user.
    function getUserBets(address _user) external view returns (uint256[] memory) {
        return userBets[_user];
    }

    /// @notice All bet IDs placed in a market.
    function getMarketBets(uint256 _marketId) external view returns (uint256[] memory) {
        return marketBets[_marketId];
    }

    /**
     * @notice Return full market details.
     * @return id            Market ID.
     * @return question      Market question string.
     * @return description   Extended description.
     * @return outcomes      Array of outcome labels.
     * @return resolutionTime Unix timestamp after which resolution is allowed.
     * @return arbitrator    Address authorised to resolve.
     * @return creator       Address that created the market.
     * @return status        Current MarketStatus enum value.
     * @return totalVolume   Total collateral staked across all outcomes.
     * @return tokenAddress  Collateral token (address(0) = ETH).
     */
    function getMarket(uint256 _marketId)
        external
        view
        returns (
            uint256 id,
            string memory question,
            string memory description,
            string[] memory outcomes,
            uint256 resolutionTime,
            address arbitrator,
            address creator,
            MarketStatus status,
            uint256 totalVolume,
            address tokenAddress
        )
    {
        Market storage m = markets[_marketId];
        return (
            m.id,
            m.question,
            m.description,
            m.outcomes,
            m.resolutionTime,
            m.arbitrator,
            m.creator,
            m.status,
            m.totalVolume,
            m.tokenAddress
        );
    }
}
