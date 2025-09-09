// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title FairCoinToss — secure commit–reveal coin toss between two captains with a referee
/// @notice Each captain commits to a hidden bit (0/1) with a salt. The XOR of the two bits is the coin result.
///         0 -> Indian captain wins; 1 -> England captain wins.
/// @dev Uses deadlines, commit–reveal binding to the sender, and forfeit rules to prevent stalling.
contract FairCoinToss {
    // --- Roles ---
    address public immutable referee;
    address public immutable indianCaptain;
    address public immutable englandCaptain;

    // --- Phases ---
    enum Phase { Commit, Reveal, Finalized, Cancelled }
    Phase public phase;

    // --- Deadlines (unix seconds) ---
    uint256 public immutable commitWindow; // seconds
    uint256 public immutable revealWindow; // seconds
    uint256 public commitDeadline;
    uint256 public revealDeadline;

    // --- Commit–reveal state ---
    mapping(address => bytes32) public commitment; // h = keccak256(DOMAIN, who, bit, salt)
    mapping(address => bool)    public committed;
    mapping(address => bool)    public revealed;

    // Store revealed bits privately until finalized
    mapping(address => uint8)   private revealedBit; // 0 or 1

    // --- Result bookkeeping ---
    // coinBit: 0 or 1 when XOR-based finalize; 2 means decided by forfeit
    uint8  public coinBit;
    address public winner;

    // --- Events ---
    event Started(address indexed referee, address indexed indian, address indexed england, uint256 commitDeadline, uint256 revealWindow);
    event Committed(address indexed who, bytes32 commitmentHash);
    event RevealPhaseStarted(uint256 revealDeadline);
    event Revealed(address indexed who, uint8 bit);
    event Finalized(address indexed winner, uint8 coinBit, string reason);
    event Cancelled(string reason);

    // domain separator to make preimages unique to this contract/version
    bytes32 private constant DOMAIN = keccak256("FAIR_COIN_TOSS_V1");

    // --- Modifiers ---
    modifier onlyReferee() {
        require(msg.sender == referee, "Only referee");
        _;
    }

    modifier onlyCaptain() {
        require(msg.sender == indianCaptain || msg.sender == englandCaptain, "Only captain");
        _;
    }

    modifier inPhase(Phase p) {
        require(phase == p, "Wrong phase");
        _;
    }

    /// @param _indianCaptain address of India captain
    /// @param _englandCaptain address of England captain
    /// @param _commitWindowSeconds commit window length (seconds)
    /// @param _revealWindowSeconds reveal window length (seconds)
    constructor(
        address _indianCaptain,
        address _englandCaptain,
        uint256 _commitWindowSeconds,
        uint256 _revealWindowSeconds
    ) {
        require(_indianCaptain != address(0) && _englandCaptain != address(0), "Zero addr");
        require(_indianCaptain != _englandCaptain, "Distinct captains");
        require(_commitWindowSeconds > 0 && _revealWindowSeconds > 0, "Nonzero windows");

        referee = msg.sender;
        indianCaptain = _indianCaptain;
        englandCaptain = _englandCaptain;

        commitWindow = _commitWindowSeconds;
        revealWindow = _revealWindowSeconds;

        phase = Phase.Commit;
        commitDeadline = block.timestamp + commitWindow;

        emit Started(referee, indianCaptain, englandCaptain, commitDeadline, revealWindow);
    }

    // -------------------------
    // Helpers (pure / view)
    // -------------------------

    /// @notice Computes the commitment hash for (who, bit, salt). Use this off-chain to prepare commit.
    function computeCommitmentFor(address who, uint8 bit, bytes32 salt) public pure returns (bytes32) {
        require(bit < 2, "bit must be 0 or 1");
        return keccak256(abi.encodePacked(DOMAIN, who, bit, salt));
    }

    /// @notice Returns lightweight status bits for UI
    function getStatus()
        external
        view
        returns (
            Phase current,
            uint256 _commitDeadline,
            uint256 _revealDeadline,
            bool indianCommitted,
            bool englandCommitted,
            bool indianRevealed,
            bool englandRevealed
        )
    {
        current = phase;
        _commitDeadline = commitDeadline;
        _revealDeadline = revealDeadline;
        indianCommitted = committed[indianCaptain];
        englandCommitted = committed[englandCaptain];
        indianRevealed = revealed[indianCaptain];
        englandRevealed = revealed[englandCaptain];
    }

    // -------------------------
    // Commit phase
    // -------------------------

    /// @notice Submit your commitment hash during the commit phase.
    function commit(bytes32 h) external onlyCaptain inPhase(Phase.Commit) {
        require(block.timestamp <= commitDeadline, "Commit window closed");
        require(!committed[msg.sender], "Already committed");
        require(h != bytes32(0), "Empty hash");

        commitment[msg.sender] = h;
        committed[msg.sender] = true;
        emit Committed(msg.sender, h);

        // If both committed before the deadline, move to Reveal phase immediately
        if (committed[indianCaptain] && committed[englandCaptain]) {
            phase = Phase.Reveal;
            revealDeadline = block.timestamp + revealWindow;
            emit RevealPhaseStarted(revealDeadline);
        }
    }

    /// @notice If commit window passes and both didn't commit, the referee can cancel.
    function cancelAfterCommitTimeout() external onlyReferee inPhase(Phase.Commit) {
        require(block.timestamp > commitDeadline, "Commit window active");
        // Only cancel if both didn't commit (otherwise Reveal should start or contract is already in Reveal)
        require(!(committed[indianCaptain] && committed[englandCaptain]), "Both committed; use reveal");
        phase = Phase.Cancelled;
        emit Cancelled("Commit phase timed out; not both committed.");
    }

    // -------------------------
    // Reveal phase
    // -------------------------

    /// @notice Reveal your bit with the original salt. Only valid if your (who, bit, salt) re-hashes to your commitment.
    function reveal(uint8 bit, bytes32 salt) external onlyCaptain inPhase(Phase.Reveal) {
        require(block.timestamp <= revealDeadline, "Reveal window closed");
        require(committed[msg.sender], "Did not commit");
        require(!revealed[msg.sender], "Already revealed");
        require(bit < 2, "bit must be 0 or 1");

        bytes32 expectHash = computeCommitmentFor(msg.sender, bit, salt);
        require(expectHash == commitment[msg.sender], "Bad reveal: hash mismatch");

        revealed[msg.sender] = true;
        revealedBit[msg.sender] = bit;
        emit Revealed(msg.sender, bit);

        // If both revealed early, finalize immediately
        if (revealed[indianCaptain] && revealed[englandCaptain]) {
            _finalizeXOR();
        }
    }

    /// @notice Anyone can finalize after either: (a) both revealed, or (b) reveal window expires and exactly one revealed (forfeit win).
    function finalize() external {
        require(phase == Phase.Reveal, "Not in reveal/finalize");

        // If both revealed, XOR and finalize
        if (revealed[indianCaptain] && revealed[englandCaptain]) {
            _finalizeXOR();
            return;
        }

        // Forfeit handling after deadline
        require(block.timestamp > revealDeadline, "Reveal window not over");

        bool iRev = revealed[indianCaptain];
        bool eRev = revealed[englandCaptain];

        // Exactly one revealed -> forfeit win
        require(iRev != eRev, "No basis to forfeit (both or neither revealed)");

        phase = Phase.Finalized;
        coinBit = 2; // special code meaning "decided by forfeit"
        winner = iRev ? indianCaptain : englandCaptain;

        emit Finalized(winner, coinBit, "Forfeit: one captain failed to reveal in time.");
    }

    /// @notice Only the referee announces the winner (optional UX wrapper). Works when reveal-phase finished conditions are met.
    function refereeAnnounce() external onlyReferee inPhase(Phase.Reveal) {
        // Both revealed -> XOR finalize
        if (revealed[indianCaptain] && revealed[englandCaptain]) {
            _finalizeXOR();
            return;
        }

        // Reveal deadline passed and exactly one revealed -> forfeit finalize
        if (block.timestamp > revealDeadline) {
            bool iRev = revealed[indianCaptain];
            bool eRev = revealed[englandCaptain];

            if (iRev != eRev) {
                phase = Phase.Finalized;
                coinBit = 2;
                winner = iRev ? indianCaptain : englandCaptain;
                emit Finalized(winner, coinBit, "Forfeit: one captain failed to reveal");
                return;
            }
        }

        revert("Nothing to announce");
    }

    /// @notice If the reveal phase cannot complete (e.g., neither revealed), the referee may cancel *after* the deadline.
    function cancelAfterRevealTimeout() external onlyReferee inPhase(Phase.Reveal) {
        require(block.timestamp > revealDeadline, "Reveal window active");
        // Only cancel when neither revealed; if one revealed, caller should use finalize() for forfeit
        require(!revealed[indianCaptain] && !revealed[englandCaptain], "Cannot cancel: at least one revealed");
        phase = Phase.Cancelled;
        emit Cancelled("Reveal phase timed out; no reveals.");
    }

    // -------------------------
    // Internal
    // -------------------------

    function _finalizeXOR() internal inPhase(Phase.Reveal) {
        uint8 i = revealedBit[indianCaptain];  // 0 or 1
        uint8 e = revealedBit[englandCaptain]; // 0 or 1
        uint8 r = i ^ e;                       // XOR => unbiased coin
        coinBit = r;
        winner = (r == 0) ? indianCaptain : englandCaptain; // mapping: 0 => India, 1 => England
        phase = Phase.Finalized;
        emit Finalized(winner, coinBit, "XOR of both revealed bits.");
    }
}

