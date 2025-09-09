# FairCoinToss — Secure Internet Coin Toss

## Overview

This project implements a secure commit–reveal coin toss protocol on Ethereum using Solidity. It is designed for the captains of India and England to perform a fair coin toss over the Internet, with a referee overseeing the process.

The protocol prevents cheating, stalling, or bias by using cryptographic commitments and deadlines.

The coin toss result is determined as:
`coinBit = bitIndia XOR bitEngland`

- **0** → Indian captain wins
- **1** → England captain wins

If only one captain reveals on time, the honest captain wins by forfeit.

## Smart Contracts

- **FairCoinToss.sol**: Main contract implementing the commit–reveal protocol
- **FairCoinTossFactory.sol** (optional): Helper contract to create multiple coin toss sessions

## Roles

- **Referee**: Deploys the contract, monitors deadlines, and can cancel or announce results
- **Indian Captain**: One participant in the toss
- **England Captain**: The other participant

## Protocol Execution (Step-by-Step)

### 1. Deployment

Referee deploys `FairCoinToss.sol` with:
- Indian captain's address
- England captain's address  
- Commit phase duration (seconds)
- Reveal phase duration (seconds)

Referee's address is stored as the contract's referee.

### 2. Commit Phase (Hidden Choices)

Each captain:
1. Picks a random bit `b ∈ {0,1}`
2. Generates a random 32-byte salt `S`
3. Computes commitment: `h = keccak256(DOMAIN, captainAddress, b, S)`
   - Use helper function: `computeCommitmentFor(address who, uint8 bit, bytes32 salt)`
4. Calls `commit(h)` to store the hash on-chain

Both must commit before the deadline. If only one commits, referee cancels after the deadline.

### 3. Reveal Phase (Unhide Choices)

Each captain:
- Calls `reveal(b, S)` with the bit and salt used in commit
- The contract verifies the commitment

**Outcomes:**
- **Both reveal before deadline** → Contract finalizes automatically:
  - `coinBit = b_india XOR b_england`
  - Winner determined from coinBit
- **Only one reveals** → After deadline, anyone may call `finalize()` (or referee calls `refereeAnnounce()`):
  - The lone revealer wins by forfeit
- **Neither reveals** → Referee cancels using `cancelAfterRevealTimeout()`

### 4. Finalization

Once finalized, the contract stores:
- `winner` — address of the winning captain
- `coinBit` — 0, 1, or 2 (special code for forfeit)

**Events emitted:**
- `Finalized(winner, coinBit, reason)`
- `Cancelled(reason)`

## Security Features

- **Unbiased**: XOR of two random bits is fair
- **Hiding**: Commitments use keccak256 with salts to hide choices
- **Binding**: Commitment ties to sender's address — cannot reuse or change later
- **Deadlines**: Prevent captains from stalling or waiting to see the other's choice
- **Forfeit Rules**: If one refuses to reveal, the honest captain wins

## Remix Guide

1. Open Remix → create `FairCoinToss.sol` and paste the code
2. Compile with Solidity 0.8.20
3. Deploy contract (referee's account deploys)
4. **Commit Phase**: Each captain calls `computeCommitmentFor()` off-chain, then `commit(h)`
5. **Reveal Phase**: Each captain calls `reveal(b, S)`
6. **Finalize**:
   - If both reveal → contract finalizes automatically
   - If only one reveals → call `finalize()` after deadline
   - If neither reveals → referee calls `cancelAfterRevealTimeout()`

## Example Run

- Indian Captain chooses b = 0, salt 0x1111...
- England Captain chooses b = 1, salt 0x2222...
- Both commit their hashes
- Both reveal before deadline
- Result: coinBit = 0 XOR 1 = 1 → England wins
