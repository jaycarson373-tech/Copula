// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title TraderRegistry — the ranked set of Hyperliquid traders/vaults Copula copies
/// @notice Organizes candidate Hyperliquid traders and vaults with an on-chain performance score,
///         and commits a transparent **allocation** (which ids are copied, at what weight). The
///         scorer (a keeper) updates scores from off-chain performance (PnL, Sharpe, drawdown,
///         age); the committed allocation is what the CopyVault keeper actually mirrors, published
///         on-chain so anyone can audit what the treasury is copying and why.
contract TraderRegistry {
    struct Candidate {
        bytes32 id; // Hyperliquid wallet (as bytes32) or vault id
        int256 score; // performance score (higher = better); may be negative
        bool active;
        bool isVault; // true = HL vault, false = individual trader
    }

    address public governance;
    address public scorer; // keeper allowed to update scores and commit allocations

    mapping(bytes32 => Candidate) public candidates;
    bytes32[] public candidateIds;
    mapping(bytes32 => bool) private _known;

    // the live allocation the treasury copies
    bytes32[] public allocIds;
    mapping(bytes32 => uint16) public weightBps; // per-id weight; the committed set sums to 10000
    uint64 public allocationUpdatedAt;

    event CandidateAdded(bytes32 indexed id, bool isVault);
    event CandidateRetired(bytes32 indexed id);
    event ScoreSet(bytes32 indexed id, int256 score);
    event AllocationCommitted(bytes32[] ids, uint16[] weightsBps, uint64 at);
    event ScorerSet(address indexed scorer);
    event GovernanceTransferred(address indexed from, address indexed to);

    error NotGovernance();
    error NotScorer();
    error ZeroAddress();
    error UnknownCandidate();
    error LengthMismatch();
    error WeightsMustSumTo10000();
    error InactiveInAllocation();
    error EmptyId();

    modifier onlyGovernance() {
        if (msg.sender != governance) revert NotGovernance();
        _;
    }

    modifier onlyScorer() {
        if (msg.sender != scorer) revert NotScorer();
        _;
    }

    constructor(address governance_, address scorer_) {
        if (governance_ == address(0) || scorer_ == address(0)) revert ZeroAddress();
        governance = governance_;
        scorer = scorer_;
        emit GovernanceTransferred(address(0), governance_);
        emit ScorerSet(scorer_);
    }

    // --------------------------------------------------------------- curation

    function addCandidate(bytes32 id, bool isVault) external onlyGovernance {
        if (id == bytes32(0)) revert EmptyId();
        if (!_known[id]) {
            _known[id] = true;
            candidateIds.push(id);
        }
        candidates[id] = Candidate({id: id, score: candidates[id].score, active: true, isVault: isVault});
        emit CandidateAdded(id, isVault);
    }

    function retireCandidate(bytes32 id) external onlyGovernance {
        if (!_known[id]) revert UnknownCandidate();
        candidates[id].active = false;
        emit CandidateRetired(id);
    }

    // --------------------------------------------------------------- scoring

    function setScore(bytes32 id, int256 score) external onlyScorer {
        if (!_known[id]) revert UnknownCandidate();
        candidates[id].score = score;
        emit ScoreSet(id, score);
    }

    function setScores(bytes32[] calldata ids, int256[] calldata scores) external onlyScorer {
        if (ids.length != scores.length) revert LengthMismatch();
        for (uint256 i; i < ids.length; ++i) {
            if (!_known[ids[i]]) revert UnknownCandidate();
            candidates[ids[i]].score = scores[i];
            emit ScoreSet(ids[i], scores[i]);
        }
    }

    // --------------------------------------------------------------- allocation

    /// @notice Commit the set the treasury will copy, with weights (bps) summing to 10000. Every id
    ///         must be an active candidate. This is the transparent record of "what we're copying".
    function commitAllocation(bytes32[] calldata ids, uint16[] calldata weights) external onlyScorer {
        if (ids.length != weights.length) revert LengthMismatch();
        uint256 sum;
        for (uint256 i; i < ids.length; ++i) {
            if (!_known[ids[i]]) revert UnknownCandidate();
            if (!candidates[ids[i]].active) revert InactiveInAllocation();
            sum += weights[i];
        }
        if (sum != 10_000) revert WeightsMustSumTo10000();

        // clear previous
        for (uint256 i; i < allocIds.length; ++i) {
            weightBps[allocIds[i]] = 0;
        }
        delete allocIds;
        for (uint256 i; i < ids.length; ++i) {
            allocIds.push(ids[i]);
            weightBps[ids[i]] = weights[i];
        }
        allocationUpdatedAt = uint64(block.timestamp);
        emit AllocationCommitted(ids, weights, uint64(block.timestamp));
    }

    // --------------------------------------------------------------- views

    function candidateCount() external view returns (uint256) {
        return candidateIds.length;
    }

    function allocationSize() external view returns (uint256) {
        return allocIds.length;
    }

    function getAllocation() external view returns (bytes32[] memory ids, uint16[] memory weights) {
        ids = allocIds;
        weights = new uint16[](allocIds.length);
        for (uint256 i; i < allocIds.length; ++i) {
            weights[i] = weightBps[allocIds[i]];
        }
    }

    // --------------------------------------------------------------- admin

    function setScorer(address scorer_) external onlyGovernance {
        if (scorer_ == address(0)) revert ZeroAddress();
        scorer = scorer_;
        emit ScorerSet(scorer_);
    }

    function transferGovernance(address to) external onlyGovernance {
        if (to == address(0)) revert ZeroAddress();
        emit GovernanceTransferred(governance, to);
        governance = to;
    }
}
