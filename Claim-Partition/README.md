# Share-Weighted Payment Distributor

A trustless on-chain payment splitter built in Clarity for the Stacks blockchain. This contract distributes incoming STX and SIP-010 token balances among registered beneficiaries proportionally to their assigned share weights. It tracks cumulative inflows and per-recipient release history to compute exact claimable entitlements at any point in time.

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Constants and Configuration](#constants-and-configuration)
- [Data Structures](#data-structures)
- [Read-Only Functions](#read-only-functions)
- [Public Functions](#public-functions)
- [Error Reference](#error-reference)
- [Distribution Model](#distribution-model)
- [Security Considerations](#security-considerations)

---

## Overview

The contract operates on a pull-payment model. Rather than pushing funds to recipients on every deposit, it tracks lifetime inflows and per-recipient release history. At any time, a beneficiary can compute and claim exactly what they are owed based on their share weight relative to the total shares outstanding.

The deploying principal (`tx-sender` at deployment time) holds permanent administrative authority and is stored as `contract-owner`.

---

## Features

- Proportional STX distribution based on configurable share weights
- SIP-010 fungible token distribution with per-token whitelisting
- Dynamic recipient enrollment and removal
- Share rebalancing without disrupting existing entitlements
- Individual and batch claim workflows
- Owner-controlled suspension and resumption of operations
- Emergency STX withdrawal for stuck-fund recovery
- Overflow-safe arithmetic throughout

---

## Constants and Configuration

| Constant | Value | Description |
|---|---|---|
| `max-shares-per-recipient` | 1,000,000 | Upper bound on share units a single recipient may hold |
| `max-registered-recipients` | 100 | Maximum number of beneficiaries tracked simultaneously |

---

## Data Structures

### recipient-registry

The primary beneficiary ledger. Keyed by `principal`.

| Field | Type | Description |
|---|---|---|
| `share-units` | uint | The recipient's current share weight |
| `stx-already-released` | uint | Lifetime micro-STX transferred to this recipient |
| `is-active` | bool | Whether the recipient is currently active |

### recipient-position-index

Maps sequential numeric positions to principal addresses. Used by the batch distribution fold to iterate over registered recipients.

### token-distribution-ledger

Keyed by `{ token-contract: principal, beneficiary: principal }`. Tracks how many units of a specific token have already been released to a given recipient.

### token-cumulative-inflow

Keyed by `principal` (token contract address). Tracks the aggregate token inflow recorded for each whitelisted token.

### approved-token-registry

Whitelist of SIP-010 token contracts permitted for proportional distribution. Keyed by token contract `principal`.

---

## Read-Only Functions

### get-recipient-info

```clarity
(get-recipient-info (beneficiary principal))
```

Returns the full registry entry for a given beneficiary, or `none` if not enrolled.

---

### get-recipient-at-index

```clarity
(get-recipient-at-index (position uint))
```

Returns the principal stored at a sequential position in the registration index.

---

### get-aggregate-share-units

```clarity
(get-aggregate-share-units)
```

Returns the sum of all active share units across every registered beneficiary.

---

### get-cumulative-stx-distributed

```clarity
(get-cumulative-stx-distributed)
```

Returns the lifetime total of micro-STX the contract has transferred to beneficiaries.

---

### get-registered-recipient-count

```clarity
(get-registered-recipient-count)
```

Returns the count of currently enrolled beneficiary addresses.

---

### get-contract-stx-balance

```clarity
(get-contract-stx-balance)
```

Returns the live STX balance held by the contract principal.

---

### is-contract-suspended

```clarity
(is-contract-suspended)
```

Returns `true` when administrative operations are suspended.

---

### is-token-approved

```clarity
(is-token-approved (token-address principal))
```

Returns `true` when the specified token contract appears in the whitelist.

---

### calculate-claimable-stx

```clarity
(calculate-claimable-stx (beneficiary principal))
```

Computes how much STX a beneficiary is entitled to claim at the current block. Returns `u0` if the beneficiary is not found.

Formula:

```
entitlement = (total-ever-received * share-units / aggregate-share-units) - stx-already-released
```

Where `total-ever-received = current-contract-balance + cumulative-stx-distributed`.

---

### calculate-claimable-tokens

```clarity
(calculate-claimable-tokens (token-address principal) (beneficiary principal))
```

Computes how many units of a specific SIP-010 token a beneficiary is entitled to claim.

Formula:

```
entitlement = (total-token-inflow * share-units / aggregate-share-units) - previously-released-tokens
```

---

### get-protocol-summary

```clarity
(get-protocol-summary)
```

Returns a concise protocol snapshot containing aggregate shares, total STX released, recipient count, current contract balance, suspension status, and the owner principal.

---

### get-first-ten-recipients

```clarity
(get-first-ten-recipients)
```

Returns the principals of the first ten recipients in registration order (positions 0-9). Positions with no registered address return `none`.

---

### receive-payment

```clarity
(receive-payment)
```

A no-op read-only entry point that returns `true` when the contract is accepting payments (i.e., not suspended). STX balances increase via direct transfers; this function acts as a liveness guard.

---

## Public Functions

### approve-token-contract

```clarity
(approve-token-contract (token-address principal))
```

Adds a SIP-010 token contract to the whitelist, permitting proportional token distributions.

**Access:** Owner only.

---

### revoke-token-approval

```clarity
(revoke-token-approval (token-address principal))
```

Removes a previously approved token contract from the whitelist.

**Access:** Owner only.

---

### enroll-recipient

```clarity
(enroll-recipient (beneficiary principal) (initial-share-units uint))
```

Enrolls a new beneficiary with an initial share-unit allocation. The share ratio determines what fraction of future inflows this address may claim.

**Access:** Owner only. Contract must not be suspended.

**Constraints:**
- `beneficiary` must be a standard principal, not the contract itself or the owner
- `initial-share-units` must be between 1 and `max-shares-per-recipient` (1,000,000)
- The recipient must not already be registered
- The recipient roster must not have reached `max-registered-recipients` (100)

---

### update-recipient-shares

```clarity
(update-recipient-shares (beneficiary principal) (new-share-units uint))
```

Adjusts the share-unit allocation for an already-enrolled beneficiary. Rebalances the aggregate total by removing the old allocation before applying the new one.

**Access:** Owner only. Contract must not be suspended.

---

### remove-recipient

```clarity
(remove-recipient (beneficiary principal))
```

Removes a beneficiary from the registry. Any outstanding STX entitlement is settled to the recipient before the record is deleted and their share units are subtracted from the aggregate.

**Access:** Owner only. Contract must not be suspended.

---

### release-stx-to-recipient

```clarity
(release-stx-to-recipient (beneficiary principal))
```

Transfers the outstanding STX entitlement to a single beneficiary. Entitlement is computed lazily from cumulative inflow minus amounts already released.

**Access:** Public. Contract must not be suspended.

**Returns:** `(ok amount-sent)` on success.

---

### release-tokens-to-recipient

```clarity
(release-tokens-to-recipient (token-contract <fungible-token-trait>) (beneficiary principal))
```

Transfers the outstanding token entitlement for an approved SIP-010 token to a single beneficiary.

**Access:** Public. Contract must not be suspended. Token must be whitelisted.

**Returns:** `(ok amount-sent)` on success.

---

### release-all-pending-stx

```clarity
(release-all-pending-stx)
```

Iterates over the first ten registered recipients (positions 0-9) and releases any pending STX to each. Recipients with no claimable balance are silently skipped rather than reverting the batch.

**Access:** Public. Contract must not be suspended. At least one share must be registered.

**Returns:** `(ok total-distributed)` on success.

---

### set-suspension-status

```clarity
(set-suspension-status (suspend bool))
```

Toggles the operational suspension flag. Pass `true` to suspend all operations, `false` to resume.

**Access:** Owner only.

---

### emergency-withdraw-stx

```clarity
(emergency-withdraw-stx (withdrawal-amount uint))
```

Allows the owner to withdraw an arbitrary STX amount in emergency situations. Does not affect share accounting and is intended solely for stuck-fund recovery.

**Access:** Owner only.

---

## Error Reference

| Constant | Code | Description |
|---|---|---|
| `ERR-UNAUTHORIZED-ACCESS` | u100 | Caller is not the contract owner |
| `ERR-INVALID-RECIPIENT-ADDRESS` | u101 | Address is the contract, the owner, or not a standard principal; or the recipient roster is full |
| `ERR-INVALID-SHARE-AMOUNT` | u102 | Share value is zero or exceeds `max-shares-per-recipient` |
| `ERR-RECIPIENT-ALREADY-REGISTERED` | u103 | The address is already enrolled |
| `ERR-RECIPIENT-NOT-REGISTERED` | u104 | No registry entry found for the address, or recipient is inactive |
| `ERR-NO-PENDING-DISTRIBUTION` | u105 | Claimable balance is zero |
| `ERR-INSUFFICIENT-CONTRACT-BALANCE` | u106 | Contract holds less STX than the requested amount |
| `ERR-ARITHMETIC-OVERFLOW` | u107 | An addition would overflow or a subtraction would underflow |
| `ERR-OPERATIONS-SUSPENDED` | u109 | The contract is administratively suspended |
| `ERR-TOKEN-NOT-AUTHORIZED` | u110 | Token is not on the whitelist or is not a standard principal |
| `ERR-NO-SHARES-REGISTERED` | u111 | No share units exist (aggregate is zero) |

---

## Distribution Model

The contract uses a cumulative pull-payment model:

1. STX or approved tokens are sent directly to the contract address.
2. For STX: the contract tracks `cumulative-stx-distributed` (total ever paid out) and derives `total-ever-received` as the sum of the current on-chain balance and that cumulative figure.
3. Each recipient's pro-rata entitlement is `(total-ever-received * share-units) / aggregate-share-units`.
4. Subtracting the `stx-already-released` field from that entitlement gives the currently claimable amount.
5. Claims can be triggered individually via `release-stx-to-recipient` or in bulk for the first ten recipients via `release-all-pending-stx`.

For SIP-010 tokens, the same logic applies using `token-cumulative-inflow` per token contract and `token-distribution-ledger` per recipient-token pair. The owner must call `record-token-inflow` (or the equivalent deposit mechanism) and whitelist the token via `approve-token-contract` before token claims are possible.

---