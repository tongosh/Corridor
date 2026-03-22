# Corridor

Cross-border remittance escrow on the Stacks blockchain. Funds are locked on the send side and released on the receive side only after a confirmed FX rate is submitted by an authorized oracle. The protocol supports dispute resolution, expiry-based refunds, and configurable protocol fees.

---

## Table of Contents

- [Overview](#overview)
- [How It Works](#how-it-works)
- [Features](#features)
- [Contract Architecture](#contract-architecture)
  - [Constants](#constants)
  - [Data Vars](#data-vars)
  - [Data Maps](#data-maps)
- [Transfer Lifecycle](#transfer-lifecycle)
- [Contract Functions](#contract-functions)
  - [Oracle Management](#oracle-management)
  - [Protocol Configuration](#protocol-configuration)
  - [Core Transfer Functions](#core-transfer-functions)
  - [Dispute Management](#dispute-management)
  - [Read-Only Functions](#read-only-functions)
- [Error Reference](#error-reference)
- [FX Rate Precision](#fx-rate-precision)
- [Fee Model](#fee-model)
- [Installation](#installation)
- [Deployment](#deployment)
- [Usage Examples](#usage-examples)
- [Security Considerations](#security-considerations)

---

## Overview

Corridor is a non-custodial cross-border remittance escrow smart contract written in Clarity for the Stacks blockchain. It enables senders to lock STX in escrow, have a trusted oracle attest to a foreign exchange rate, and release the converted amount to a recipient — all enforced trustlessly on-chain.

The contract is designed for remittance corridors where the sending party operates in one currency (represented by STX) and the receiving party expects a different fiat or crypto denomination. The oracle bridge confirms the rate; the contract enforces the payout.

---

## How It Works

1. A sender calls `lock-transfer`, specifying the recipient, gross STX amount, source/target currency codes, and an optional memo. The STX is held in the contract.
2. An authorized oracle calls `confirm-fx-rate`, submitting the exchange rate for that transfer. The contract calculates the converted target-currency amount and moves the transfer to the `CONFIRMED` state.
3. The recipient (or the contract owner acting on their behalf) calls `release-transfer`. The net STX amount is paid to the recipient and the protocol fee is forwarded to the treasury.
4. If something goes wrong, either party can raise a dispute. The contract owner adjudicates and either releases funds to the recipient or refunds the sender.
5. If a transfer expires before being confirmed or released, the sender reclaims the full gross amount via `claim-expired-refund`.

---

## Features

- Trustless two-sided escrow enforced entirely on-chain
- Oracle-attested FX confirmation with on-chain converted-amount calculation
- Configurable protocol fee in basis points with a hard maximum of 2%
- Separate treasury address for fee collection
- Transfer expiry with automatic refund eligibility after the expiry block
- Sender-initiated cancellation while a transfer is still in the locked state
- Dispute resolution workflow with owner adjudication
- Sender and recipient transfer indexes (last 20 transfers each)
- Per-oracle submission tracking
- Protocol-level statistics: total locked, released, and fees collected
- Preview helpers for fee calculation and FX conversion before committing

---

## Contract Architecture

### Constants

| Constant | Value | Description |
|---|---|---|
| `STATE-LOCKED` | `u1` | Funds escrowed, awaiting FX confirmation |
| `STATE-CONFIRMED` | `u2` | FX rate confirmed, ready to release |
| `STATE-RELEASED` | `u3` | Funds released to recipient |
| `STATE-CANCELLED` | `u4` | Transfer cancelled and refunded |
| `STATE-DISPUTED` | `u5` | Transfer under dispute resolution |
| `DEFAULT-EXPIRY-BLOCKS` | `u1008` | Approximately 7 days at 10 minutes per block |
| `FEE-DENOM` | `u10000` | Basis point denominator |
| `MAX-FEE-BPS` | `u200` | Maximum protocol fee of 2% |
| `FX-PRECISION` | `u1000000` | FX rates stored as rate multiplied by 1,000,000 |

### Data Vars

| Variable | Default | Description |
|---|---|---|
| `next-transfer-id` | `u1` | Auto-incrementing transfer ID counter |
| `protocol-fee-bps` | `u30` | Protocol fee in basis points (default 0.3%) |
| `treasury` | Contract owner | Principal that receives protocol fees |
| `total-locked-stx` | `u0` | Cumulative STX locked across all transfers |
| `total-released-stx` | `u0` | Cumulative STX released to recipients |
| `total-fees-collected` | `u0` | Cumulative protocol fees collected |

### Data Maps

**`oracles`** — Keyed by oracle principal.

| Field | Type | Description |
|---|---|---|
| `active` | `bool` | Whether the oracle is currently authorized |
| `name` | `string-ascii 64` | Human-readable oracle name |
| `added-at` | `uint` | Block height when the oracle was registered |
| `submissions` | `uint` | Total FX confirmations submitted |

**`transfers`** — Keyed by transfer ID.

| Field | Type | Description |
|---|---|---|
| `sender` | `principal` | Address that locked the funds |
| `recipient` | `principal` | Address that receives the net amount |
| `amount-stx` | `uint` | Gross amount locked in microSTX |
| `fee-stx` | `uint` | Protocol fee in microSTX |
| `net-amount-stx` | `uint` | Amount after fee deduction |
| `source-currency` | `string-ascii 8` | ISO currency code of the sending side |
| `target-currency` | `string-ascii 8` | ISO currency code of the receiving side |
| `fx-rate` | `uint` | Confirmed exchange rate times FX-PRECISION |
| `converted-amount` | `uint` | Calculated target-currency units times FX-PRECISION |
| `state` | `uint` | Current lifecycle state |
| `created-at` | `uint` | Block height at creation |
| `expires-at` | `uint` | Block height at expiry |
| `confirmed-at` | `uint` | Block height when FX was confirmed |
| `released-at` | `uint` | Block height when funds were released |
| `oracle` | `optional principal` | Oracle that submitted the FX rate |
| `memo` | `string-ascii 128` | Optional sender memo |

**`sender-transfers`** — Keyed by sender principal. Stores a list of up to 20 transfer IDs.

**`recipient-transfers`** — Keyed by recipient principal. Stores a list of up to 20 transfer IDs.

**`disputes`** — Keyed by transfer ID.

| Field | Type | Description |
|---|---|---|
| `raised-by` | `principal` | Who raised the dispute |
| `reason` | `string-ascii 256` | Reason for the dispute |
| `raised-at` | `uint` | Block height when raised |
| `resolved` | `bool` | Whether the dispute has been resolved |
| `resolution` | `string-ascii 256` | Resolution text from the owner |
| `resolved-at` | `uint` | Block height of resolution |

---

## Transfer Lifecycle

```
LOCKED --> CONFIRMED --> RELEASED
   |              |
   |              +--> DISPUTED --> RELEASED
   |              |            \-> CANCELLED
   +--> CANCELLED (sender cancels before FX confirmation)
   +--> CANCELLED (claim-expired-refund after expiry)
   +--> DISPUTED --> RELEASED
               \-> CANCELLED
```

---

## Contract Functions

### Oracle Management

These functions are restricted to the contract owner.

---

#### `add-oracle`

Registers a new authorized FX oracle.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `oracle` | `principal` | Principal address of the oracle |
| `name` | `string-ascii 64` | Display name for the oracle |

**Returns** `(ok true)` on success.

**Errors** `ERR-NOT-OWNER`, `ERR-ORACLE-EXISTS`

---

#### `deactivate-oracle`

Suspends an oracle, preventing it from submitting FX confirmations.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `oracle` | `principal` | Principal address of the oracle to deactivate |

**Returns** `(ok true)` on success.

**Errors** `ERR-NOT-OWNER`, `ERR-ORACLE-NOT-FOUND`

---

#### `reactivate-oracle`

Restores a previously deactivated oracle to active status.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `oracle` | `principal` | Principal address of the oracle to reactivate |

**Returns** `(ok true)` on success.

**Errors** `ERR-NOT-OWNER`, `ERR-ORACLE-NOT-FOUND`

---

### Protocol Configuration

These functions are restricted to the contract owner.

---

#### `set-protocol-fee`

Updates the protocol fee in basis points. One basis point equals 0.01%. The maximum allowed value is `u200` (2%).

**Parameters**

| Name | Type | Description |
|---|---|---|
| `fee-bps` | `uint` | New fee in basis points |

**Returns** `(ok true)` on success.

**Errors** `ERR-NOT-OWNER`, `ERR-FEE-TOO-HIGH`

---

#### `set-treasury`

Updates the principal that receives protocol fees on release.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `new-treasury` | `principal` | New treasury address |

**Returns** `(ok true)` on success.

**Errors** `ERR-NOT-OWNER`

---

### Core Transfer Functions

---

#### `lock-transfer`

Locks STX in escrow and creates a new transfer record. The sender must hold at least `amount-stx` microSTX. The gross amount includes the protocol fee; the net amount (what the recipient will receive in STX) is calculated and stored at creation time.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `recipient` | `principal` | Address of the intended recipient |
| `amount-stx` | `uint` | Gross amount in microSTX including the protocol fee |
| `source-currency` | `string-ascii 8` | ISO code of the sending currency (e.g., `"USD"`) |
| `target-currency` | `string-ascii 8` | ISO code of the target currency (e.g., `"EUR"`) |
| `memo` | `string-ascii 128` | Optional reference string |
| `expiry-blocks` | `(optional uint)` | Custom expiry in blocks; defaults to `u1008` (~7 days) |

**Returns** `(ok uint)` where the uint is the new transfer ID.

**Errors** `ERR-ZERO-AMOUNT`, `ERR-SELF-TRANSFER`, `ERR-INSUFFICIENT-FUNDS`

**Events emitted** `transfer-locked`

---

#### `confirm-fx-rate`

Called by an authorized oracle to submit the confirmed FX rate for a locked transfer. The contract computes the converted target-currency amount and advances the transfer to `STATE-CONFIRMED`.

The FX rate must be expressed as the raw rate multiplied by `FX-PRECISION` (`u1000000`). For example, if 1 STX equals 1.25 EUR, submit `u1250000`.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `transfer-id` | `uint` | ID of the transfer to confirm |
| `fx-rate` | `uint` | Exchange rate multiplied by 1,000,000 |

**Returns** `(ok uint)` where the uint is the calculated `converted-amount`.

**Errors** `ERR-NOT-ORACLE`, `ERR-TRANSFER-NOT-FOUND`, `ERR-INVALID-STATE`, `ERR-EXPIRED`, `ERR-INVALID-FX-RATE`

**Events emitted** `fx-confirmed`

---

#### `release-transfer`

Releases the net STX amount to the recipient and forwards the protocol fee to the treasury. Can be called by the recipient or the contract owner.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `transfer-id` | `uint` | ID of the transfer to release |

**Returns** `(ok true)` on success.

**Errors** `ERR-NOT-RECIPIENT`, `ERR-TRANSFER-NOT-FOUND`, `ERR-INVALID-STATE`, `ERR-EXPIRED`

**Events emitted** `transfer-released`

---

#### `cancel-transfer`

Cancels a transfer that is still in the `LOCKED` state (before FX confirmation) and refunds the full gross amount — including the fee — to the sender. Can be called by the sender or the contract owner.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `transfer-id` | `uint` | ID of the transfer to cancel |

**Returns** `(ok true)` on success.

**Errors** `ERR-NOT-SENDER`, `ERR-TRANSFER-NOT-FOUND`, `ERR-INVALID-STATE`

**Events emitted** `transfer-cancelled`

---

#### `claim-expired-refund`

After the expiry block height has been reached, the sender can reclaim the full gross amount from a transfer that was never released or cancelled. Applies to transfers in `LOCKED` or `CONFIRMED` state.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `transfer-id` | `uint` | ID of the expired transfer |

**Returns** `(ok true)` on success.

**Errors** `ERR-NOT-SENDER`, `ERR-TRANSFER-NOT-FOUND`, `ERR-INVALID-STATE`, `ERR-NOT-EXPIRED`

**Events emitted** `expired-refund-claimed`

---

### Dispute Management

---

#### `raise-dispute`

Raises a dispute on a transfer in `LOCKED` or `CONFIRMED` state. Either the sender or the recipient may raise a dispute. The transfer moves to `STATE-DISPUTED` and no further automated actions can occur until the owner resolves it.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `transfer-id` | `uint` | ID of the transfer to dispute |
| `reason` | `string-ascii 256` | Description of the dispute |

**Returns** `(ok true)` on success.

**Errors** `ERR-NOT-SENDER`, `ERR-TRANSFER-NOT-FOUND`, `ERR-INVALID-STATE`

**Events emitted** `dispute-raised`

---

#### `resolve-dispute`

Owner-only function to settle a disputed transfer. Passing `release: true` sends the net amount to the recipient and the fee to the treasury. Passing `release: false` refunds the full gross amount to the sender.

**Parameters**

| Name | Type | Description |
|---|---|---|
| `transfer-id` | `uint` | ID of the disputed transfer |
| `release` | `bool` | `true` to pay recipient, `false` to refund sender |
| `resolution` | `string-ascii 256` | Text explanation of the resolution |

**Returns** `(ok true)` on success.

**Errors** `ERR-NOT-OWNER`, `ERR-TRANSFER-NOT-FOUND`, `ERR-INVALID-STATE`

**Events emitted** `dispute-resolved`

---

### Read-Only Functions

---

#### `get-transfer`

Returns the full transfer record for a given ID, or `none` if it does not exist.

**Parameters** `transfer-id: uint`

**Returns** `(optional { ... })` — full transfer map entry.

---

#### `get-transfer-state`

Returns only the numeric state of a transfer.

**Parameters** `transfer-id: uint`

**Returns** `(ok uint)` or `ERR-TRANSFER-NOT-FOUND`.

---

#### `get-oracle-info`

Returns the oracle record for a given principal, or `none` if not registered.

**Parameters** `oracle: principal`

**Returns** `(optional { active, name, added-at, submissions })`.

---

#### `is-oracle-active`

Returns `true` if the given principal is a currently active oracle.

**Parameters** `oracle: principal`

**Returns** `bool`.

---

#### `get-sender-transfers`

Returns the list of up to 20 most recent transfer IDs for a given sender.

**Parameters** `sender: principal`

**Returns** `{ ids: (list 20 uint) }`.

---

#### `get-recipient-transfers`

Returns the list of up to 20 most recent transfer IDs for a given recipient.

**Parameters** `recipient: principal`

**Returns** `{ ids: (list 20 uint) }`.

---

#### `get-dispute`

Returns the dispute record for a transfer, or `none` if no dispute exists.

**Parameters** `transfer-id: uint`

**Returns** `(optional { raised-by, reason, raised-at, resolved, resolution, resolved-at })`.

---

#### `get-protocol-fee-bps`

Returns the current protocol fee in basis points.

**Returns** `uint`.

---

#### `get-treasury`

Returns the current treasury principal.

**Returns** `principal`.

---

#### `get-next-transfer-id`

Returns the next transfer ID that will be assigned. Subtract one to get the total number of transfers created.

**Returns** `uint`.

---

#### `get-protocol-stats`

Returns aggregate protocol statistics.

**Returns**

```
{
  total-locked-stx:     uint,
  total-released-stx:   uint,
  total-fees-collected: uint,
  total-transfers:      uint
}
```

---

#### `preview-transfer`

Calculates the fee and net amount for a given gross STX amount at the current protocol fee rate without modifying state.

**Parameters** `amount-stx: uint`

**Returns**

```
{
  gross-amount: uint,
  fee-bps:      uint,
  fee-stx:      uint,
  net-amount:   uint
}
```

---

#### `preview-conversion`

Calculates the target-currency converted amount given a net STX amount and an FX rate. The result is expressed in target-currency units multiplied by `FX-PRECISION`.

**Parameters** `net-stx: uint`, `fx-rate: uint`

**Returns** `uint` — converted amount times 1,000,000.

---

#### `is-transfer-expired`

Returns `true` if the current block height is at or beyond the transfer's expiry block.

**Parameters** `transfer-id: uint`

**Returns** `bool`.

---

## Error Reference

| Code | Constant | Condition |
|---|---|---|
| `u100` | `ERR-NOT-OWNER` | Caller is not the contract owner |
| `u101` | `ERR-NOT-ORACLE` | Caller is not an active oracle |
| `u102` | `ERR-NOT-SENDER` | Caller is not the transfer sender |
| `u103` | `ERR-NOT-RECIPIENT` | Caller is not the transfer recipient |
| `u104` | `ERR-TRANSFER-NOT-FOUND` | Transfer ID does not exist |
| `u105` | `ERR-INVALID-STATE` | Operation not permitted in the current state |
| `u106` | `ERR-INSUFFICIENT-FUNDS` | Net amount after fee is zero or negative |
| `u107` | `ERR-EXPIRED` | Transfer has passed its expiry block |
| `u108` | `ERR-NOT-EXPIRED` | Transfer has not yet reached its expiry block |
| `u109` | `ERR-ZERO-AMOUNT` | Amount must be greater than zero |
| `u110` | `ERR-ORACLE-EXISTS` | Oracle principal is already registered |
| `u111` | `ERR-ORACLE-NOT-FOUND` | Oracle principal is not registered |
| `u112` | `ERR-INVALID-FX-RATE` | FX rate must be greater than zero |
| `u113` | `ERR-SELF-TRANSFER` | Sender and recipient cannot be the same principal |
| `u114` | `ERR-FEE-TOO-HIGH` | Requested fee exceeds the 2% maximum |

---

## FX Rate Precision

Exchange rates are stored and submitted as integers scaled by `FX-PRECISION` (`u1000000`). This avoids floating-point arithmetic in Clarity.

**Examples**

| Real Rate | Stored Value |
|---|---|
| 1 STX = 1.00 USD | `u1000000` |
| 1 STX = 1.25 EUR | `u1250000` |
| 1 STX = 0.85 GBP | `u850000` |
| 1 STX = 110.50 JPY | `u110500000` |

The converted amount returned by `confirm-fx-rate` and `preview-conversion` is similarly scaled by `FX-PRECISION`. Divide by `1000000` to obtain the human-readable target-currency amount.

**Converted amount formula**

```
converted-amount = (net-amount-stx * fx-rate) / FX-PRECISION
```

---

## Fee Model

The protocol fee is expressed in basis points where `10000` equals 100%.

- Default fee: `u30` (0.3%)
- Maximum fee: `u200` (2%)
- Fee is deducted from the gross amount at lock time
- On release, the net amount goes to the recipient and the fee goes to the treasury
- On cancellation or expired refund, the full gross amount (including the fee) is returned to the sender — no fee is charged for unrendered service

**Fee calculation**

```
fee = (amount-stx * protocol-fee-bps) / 10000
net-amount = amount-stx - fee
```

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) version 2.0 or later
- [Node.js](https://nodejs.org/) version 18 or later (for testing with Vitest)
- Git

### Install Clarinet

```bash
# macOS via Homebrew
brew install clarinet

# Or via cargo
cargo install clarinet
```

### Clone and Initialize

```bash
git clone https://github.com/your-org/corridor.git
cd corridor
```

### Create the Clarinet Project

If starting from scratch, initialize a Clarinet project and add the contract:

```bash
clarinet new corridor
cd corridor
clarinet contract new corridor
```

Copy the contract source into `contracts/corridor.clar`.

### Verify the Project

```bash
clarinet check
```

This runs the Clarity type checker and reports any syntax or type errors.

### Run Tests

```bash
clarinet test
```

---

## Deployment

### Testnet Deployment

1. Configure your deployer account in `settings/Devnet.toml` or `settings/Testnet.toml`.

2. Ensure your wallet has sufficient STX for the deployment transaction. You can obtain testnet STX from the [Stacks testnet faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

3. Deploy using the Clarinet CLI:

```bash
clarinet deployments generate --testnet
clarinet deployments apply --testnet
```

4. Note the deployed contract address from the output. It will follow the format:

```
ST1XXXXXXXXXXXXXXXXXXXXXXXXXXXX.corridor
```

### Mainnet Deployment

1. Ensure your mainnet deployer key is configured and funded.

2. Generate and review the deployment plan:

```bash
clarinet deployments generate --mainnet
```

3. Carefully review the generated plan at `deployments/default.mainnet-plan.yaml`.

4. Apply the deployment:

```bash
clarinet deployments apply --mainnet
```

### Post-Deployment Setup

After deploying, the contract owner must perform initial configuration before any transfers can be processed.

**Register at least one oracle**

```bash
clarinet console
```

```clarity
(contract-call? .corridor add-oracle
  'ST1ORACLE_PRINCIPAL_ADDRESS_HERE
  "My FX Oracle v1")
```

**Optionally update the protocol fee**

```clarity
(contract-call? .corridor set-protocol-fee u50)
```

**Optionally update the treasury address**

```clarity
(contract-call? .corridor set-treasury 'ST1TREASURY_ADDRESS_HERE)
```

---

## Usage Examples

All examples use Clarinet console syntax. Replace principals and amounts with real values.

### Lock a Transfer

```clarity
;; Lock 1,000,000 microSTX (1 STX) from USD to EUR
(contract-call? .corridor lock-transfer
  'ST1RECIPIENT_ADDRESS
  u1000000
  "USD"
  "EUR"
  "Invoice #1042"
  none)
```

### Confirm an FX Rate (Oracle)

```clarity
;; Submit rate: 1 STX = 1.25 EUR (stored as 1250000)
(contract-call? .corridor confirm-fx-rate u1 u1250000)
```

### Release a Transfer (Recipient)

```clarity
(contract-call? .corridor release-transfer u1)
```

### Cancel a Transfer (Sender)

```clarity
(contract-call? .corridor cancel-transfer u1)
```

### Claim an Expired Refund

```clarity
(contract-call? .corridor claim-expired-refund u1)
```

### Preview a Transfer

```clarity
;; Check fee and net amount before locking
(contract-call? .corridor preview-transfer u1000000)
;; => { gross-amount: u1000000, fee-bps: u30, fee-stx: u3000, net-amount: u997000 }
```

### Preview a Conversion

```clarity
;; How much EUR would 997000 microSTX yield at rate 1250000?
(contract-call? .corridor preview-conversion u997000 u1250000)
;; => u1246250 (i.e., ~1.24625 EUR * FX-PRECISION)
```

### Raise a Dispute

```clarity
(contract-call? .corridor raise-dispute u1 "Incorrect FX rate applied")
```

### Resolve a Dispute (Owner)

```clarity
;; Resolve in favor of the recipient
(contract-call? .corridor resolve-dispute u1 true "Rate verified, releasing to recipient")

;; Resolve in favor of the sender
(contract-call? .corridor resolve-dispute u1 false "Rate discrepancy confirmed, refunding sender")
```

---

## Security Considerations

**Oracle trust model.** The contract relies on authorized oracle principals to submit accurate FX rates. The security of the FX confirmation step is bounded by the integrity of the oracle operator. A compromised or malicious oracle can submit an incorrect rate. Operators should use multi-signature oracle infrastructure and rotate keys regularly.

**Contract owner privileges.** The contract owner can cancel transfers, release disputed funds, and deactivate oracles. The owner principal is set immutably at deploy time to `tx-sender`. Use a multi-signature wallet or a DAO-controlled principal for the deployer to avoid single-point-of-failure governance.

**No upgradability.** Clarity contracts are not upgradeable after deployment. Verify the contract thoroughly on testnet before mainnet deployment. Any bug fixes require deploying a new contract instance.

**Transfer index capacity.** The sender and recipient indexes store only the most recent 20 transfer IDs. Older IDs are dropped from the index but remain queryable directly via `get-transfer` using the ID. Off-chain indexers should track the `transfer-locked` event to maintain complete histories.

**Expiry clock.** The expiry window is measured in Stacks block heights, not wall-clock time. Block production rates can vary. The default of `u1008` blocks corresponds to approximately 7 days at the nominal 10-minute block time but may be shorter or longer in practice.

**STX amounts are in microSTX.** All amount parameters use microSTX (1 STX = 1,000,000 microSTX). Ensure any front-end or integration layer converts correctly before calling contract functions.