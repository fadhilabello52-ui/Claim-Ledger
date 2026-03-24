;; Share-Weighted Payment Distributor
;; A trustless on-chain payment splitter that distributes incoming STX and SIP-010
;; token balances among registered beneficiaries proportionally to their assigned
;; share weights. Tracks cumulative inflows and per-recipient release history to
;; compute exact claimable entitlements at any point in time. Supports dynamic
;; recipient enrollment, share rebalancing, per-token whitelisting, individual and
;; batch claim workflows, and owner-controlled pause and emergency withdrawal.

(define-trait fungible-token-trait
  (
    (transfer (uint principal principal (optional (buff 34))) (response bool uint))
    (get-balance (principal) (response uint uint))
  )
)

;; The deploying principal holds permanent administrative authority over this contract
(define-constant contract-owner tx-sender)

;; Error constants - all operations that fail return one of the responses below
(define-constant ERR-UNAUTHORIZED-ACCESS (err u100))
(define-constant ERR-INVALID-RECIPIENT-ADDRESS (err u101))
(define-constant ERR-INVALID-SHARE-AMOUNT (err u102))
(define-constant ERR-RECIPIENT-ALREADY-REGISTERED (err u103))
(define-constant ERR-RECIPIENT-NOT-REGISTERED (err u104))
(define-constant ERR-NO-PENDING-DISTRIBUTION (err u105))
(define-constant ERR-INSUFFICIENT-CONTRACT-BALANCE (err u106))
(define-constant ERR-ARITHMETIC-OVERFLOW (err u107))
(define-constant ERR-OPERATIONS-SUSPENDED (err u109))
(define-constant ERR-TOKEN-NOT-AUTHORIZED (err u110))
(define-constant ERR-NO-SHARES-REGISTERED (err u111))

;; Upper bound on share units a single recipient may hold
(define-constant max-shares-per-recipient u1000000)

;; Maximum number of beneficiaries the contract will track simultaneously
(define-constant max-registered-recipients u100)

;; Tracks whether the contract is administratively suspended
(define-data-var contract-suspended bool false)

;; Running total of all share units currently assigned across active recipients
(define-data-var aggregate-share-units uint u0)

;; Lifetime STX (in micro-STX) that the contract has transferred out to beneficiaries
(define-data-var cumulative-stx-distributed uint u0)

;; How many beneficiary addresses are currently enrolled
(define-data-var registered-recipient-count uint u0)

;; Primary beneficiary ledger: stores share weight, lifetime STX released, and active flag
(define-map recipient-registry principal
  { share-units: uint, stx-already-released: uint, is-active: bool }
)

;; Numeric index - principal mapping used by the batch distribution fold
(define-map recipient-position-index uint principal)

;; Per-token, per-recipient record of how many tokens have already been released
(define-map token-distribution-ledger { token-contract: principal, beneficiary: principal } uint)

;; Tracks the aggregate token inflow recorded for each whitelisted token
(define-map token-cumulative-inflow principal uint)

;; Whitelist of SIP-010 token contracts permitted for proportional distribution
(define-map approved-token-registry principal bool)

;; Returns the full registry entry for a given beneficiary, or none if not enrolled
(define-read-only (get-recipient-info (beneficiary principal))
  (map-get? recipient-registry beneficiary)
)

;; Returns the principal stored at a sequential position in the index
(define-read-only (get-recipient-at-index (position uint))
  (map-get? recipient-position-index position)
)

;; Returns the sum of all active share units across every registered beneficiary
(define-read-only (get-aggregate-share-units)
  (var-get aggregate-share-units)
)

;; Returns the lifetime total of micro-STX the contract has transferred to beneficiaries
(define-read-only (get-cumulative-stx-distributed)
  (var-get cumulative-stx-distributed)
)

;; Returns the count of currently enrolled beneficiary addresses
(define-read-only (get-registered-recipient-count)
  (var-get registered-recipient-count)
)

;; Returns the live STX balance held by the contract principal
(define-read-only (get-contract-stx-balance)
  (stx-get-balance (as-contract tx-sender))
)

;; Returns true when administrative operations are suspended
(define-read-only (is-contract-suspended)
  (var-get contract-suspended)
)

;; Returns true when the specified token contract appears in the whitelist
(define-read-only (is-token-approved (token-address principal))
  (default-to false (map-get? approved-token-registry token-address))
)

;; Computes how much STX a beneficiary is entitled to claim at the current block
;; Uses the pull-payment model: entitlement = (total-ever-received * share / total-shares) - already-released
(define-read-only (calculate-claimable-stx (beneficiary principal))
  (let (
    (recipient-data (unwrap! (map-get? recipient-registry beneficiary) u0))
    (total-ever-received (+ (get-contract-stx-balance) (var-get cumulative-stx-distributed)))
    (pro-rata-entitlement
      (if (is-eq (var-get aggregate-share-units) u0)
        u0
        (/ (* total-ever-received (get share-units recipient-data)) (var-get aggregate-share-units))
      )
    )
  )
    (if (>= pro-rata-entitlement (get stx-already-released recipient-data))
      (- pro-rata-entitlement (get stx-already-released recipient-data))
      u0
    )
  )
)

;; Computes how many units of a specific token a beneficiary is entitled to claim
(define-read-only (calculate-claimable-tokens (token-address principal) (beneficiary principal))
  (let (
    (recipient-data
      (default-to { share-units: u0, stx-already-released: u0, is-active: false }
                  (map-get? recipient-registry beneficiary))
    )
    (total-token-inflow (default-to u0 (map-get? token-cumulative-inflow token-address)))
    (pro-rata-token-entitlement
      (if (is-eq (var-get aggregate-share-units) u0)
        u0
        (/ (* total-token-inflow (get share-units recipient-data)) (var-get aggregate-share-units))
      )
    )
    (previously-released-tokens
      (default-to u0
        (map-get? token-distribution-ledger { token-contract: token-address, beneficiary: beneficiary }))
    )
  )
    (if (>= pro-rata-token-entitlement previously-released-tokens)
      (- pro-rata-token-entitlement previously-released-tokens)
      u0
    )
  )
)

;; Returns a concise protocol snapshot suitable for dashboards and integrations
(define-read-only (get-protocol-summary)
  {
    aggregate-shares: (var-get aggregate-share-units),
    total-stx-released: (var-get cumulative-stx-distributed),
    recipient-count: (var-get registered-recipient-count),
    contract-balance: (get-contract-stx-balance),
    is-suspended: (var-get contract-suspended),
    owner: contract-owner
  }
)

;; Returns the addresses of the first ten recipients in registration order
(define-read-only (get-first-ten-recipients)
  (map get-recipient-at-index (list u0 u1 u2 u3 u4 u5 u6 u7 u8 u9))
)

;; Validates that an address is a standard principal other than the contract itself or the owner
(define-private (is-valid-beneficiary-address (beneficiary principal))
  (and
    (not (is-eq beneficiary (as-contract tx-sender)))
    (not (is-eq beneficiary contract-owner))
    (is-standard beneficiary)
  )
)

;; Validates that a share unit value is non-zero and within the per-recipient ceiling
(define-private (is-valid-share-value (share-units uint))
  (and (> share-units u0) (<= share-units max-shares-per-recipient))
)

;; Returns true when the recipient roster has not yet reached the global cap
(define-private (has-recipient-capacity)
  (< (var-get registered-recipient-count) max-registered-recipients)
)

;; Records a new recipient address at the next available sequential index position
(define-private (append-recipient-to-index (beneficiary principal))
  (let (
    (next-position (var-get registered-recipient-count))
  )
    (asserts! (has-recipient-capacity) ERR-INVALID-RECIPIENT-ADDRESS)
    (map-set recipient-position-index next-position beneficiary)
    (var-set registered-recipient-count (+ next-position u1))
    (ok true)
  )
)

;; Overflow-safe addition: reverts if the result wraps below either operand
(define-private (safe-add (a uint) (b uint))
  (let ((result (+ a b)))
    (asserts! (>= result a) ERR-ARITHMETIC-OVERFLOW)
    (ok result)
  )
)

;; Underflow-safe subtraction: returns ERR-ARITHMETIC-OVERFLOW when b exceeds a
(define-private (safe-sub (a uint) (b uint))
  (if (>= a b)
    (ok (- a b))
    ERR-ARITHMETIC-OVERFLOW
  )
)

;; Fold handler used by release-all-pending-stx - attempts an STX release to the
;; recipient stored at recipient-index and accumulates the running distributed total
(define-private (process-recipient-at-index (recipient-index uint) (running-total (response uint uint)))
  (match running-total
    distributed-so-far
      (match (get-recipient-at-index recipient-index)
        recipient-address
          (match (release-stx-to-recipient recipient-address)
            amount-sent (ok (+ distributed-so-far amount-sent))
            ignored    (ok distributed-so-far)
          )
        (ok distributed-so-far)
      )
    err-val (err err-val)
  )
)

;; Adds a SIP-010 token contract to the whitelist, permitting proportional token distributions
(define-public (approve-token-contract (token-address principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) ERR-UNAUTHORIZED-ACCESS)
    (asserts! (is-standard token-address) ERR-TOKEN-NOT-AUTHORIZED)
    (map-set approved-token-registry token-address true)
    (ok true)
  )
)

;; Removes a previously approved token contract from the whitelist
(define-public (revoke-token-approval (token-address principal))
  (begin
    (asserts! (is-eq tx-sender contract-owner) ERR-UNAUTHORIZED-ACCESS)
    (asserts! (is-standard token-address) ERR-TOKEN-NOT-AUTHORIZED)
    (asserts! (is-some (map-get? approved-token-registry token-address)) ERR-TOKEN-NOT-AUTHORIZED)
    (map-delete approved-token-registry token-address)
    (ok true)
  )
)

;; Enrolls a new beneficiary with an initial share-unit allocation
;; The share ratio determines what fraction of future inflows this address may claim
(define-public (enroll-recipient (beneficiary principal) (initial-share-units uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) ERR-UNAUTHORIZED-ACCESS)
    (asserts! (not (var-get contract-suspended)) ERR-OPERATIONS-SUSPENDED)
    (asserts! (is-valid-beneficiary-address beneficiary) ERR-INVALID-RECIPIENT-ADDRESS)
    (asserts! (is-valid-share-value initial-share-units) ERR-INVALID-SHARE-AMOUNT)
    (asserts! (is-none (map-get? recipient-registry beneficiary)) ERR-RECIPIENT-ALREADY-REGISTERED)
    (asserts! (has-recipient-capacity) ERR-INVALID-RECIPIENT-ADDRESS)
    (let (
      (new-aggregate-shares
        (unwrap! (safe-add (var-get aggregate-share-units) initial-share-units) ERR-ARITHMETIC-OVERFLOW))
    )
      (map-set recipient-registry beneficiary
        { share-units: initial-share-units, stx-already-released: u0, is-active: true })
      (var-set aggregate-share-units new-aggregate-shares)
      (unwrap! (append-recipient-to-index beneficiary) ERR-INVALID-RECIPIENT-ADDRESS)
      (ok true)
    )
  )
)

;; Adjusts the share-unit allocation for an already-enrolled beneficiary
;; Rebalances the aggregate total by removing the old allocation before adding the new one
(define-public (update-recipient-shares (beneficiary principal) (new-share-units uint))
  (let (
    (recipient-data (unwrap! (map-get? recipient-registry beneficiary) ERR-RECIPIENT-NOT-REGISTERED))
    (previous-share-units (get share-units recipient-data))
  )
    (asserts! (is-eq tx-sender contract-owner) ERR-UNAUTHORIZED-ACCESS)
    (asserts! (not (var-get contract-suspended)) ERR-OPERATIONS-SUSPENDED)
    (asserts! (is-valid-beneficiary-address beneficiary) ERR-INVALID-RECIPIENT-ADDRESS)
    (asserts! (is-valid-share-value new-share-units) ERR-INVALID-SHARE-AMOUNT)
    (let (
      (shares-without-recipient
        (unwrap! (safe-sub (var-get aggregate-share-units) previous-share-units) ERR-ARITHMETIC-OVERFLOW))
      (updated-aggregate-shares
        (unwrap! (safe-add shares-without-recipient new-share-units) ERR-ARITHMETIC-OVERFLOW))
    )
      (var-set aggregate-share-units updated-aggregate-shares)
      (map-set recipient-registry beneficiary (merge recipient-data { share-units: new-share-units }))
      (ok true)
    )
  )
)

;; Removes a beneficiary from the registry, settling any outstanding STX entitlement first
(define-public (remove-recipient (beneficiary principal))
  (let (
    (recipient-data (unwrap! (map-get? recipient-registry beneficiary) ERR-RECIPIENT-NOT-REGISTERED))
  )
    (asserts! (is-eq tx-sender contract-owner) ERR-UNAUTHORIZED-ACCESS)
    (asserts! (not (var-get contract-suspended)) ERR-OPERATIONS-SUSPENDED)
    (asserts! (is-valid-beneficiary-address beneficiary) ERR-INVALID-RECIPIENT-ADDRESS)
    (try! (release-stx-to-recipient beneficiary))
    (let (
      (updated-aggregate-shares
        (unwrap! (safe-sub (var-get aggregate-share-units) (get share-units recipient-data)) ERR-ARITHMETIC-OVERFLOW))
    )
      (var-set aggregate-share-units updated-aggregate-shares)
      (map-delete recipient-registry beneficiary)
      (ok true)
    )
  )
)

;; Transfers the outstanding STX entitlement to a single beneficiary
;; Entitlement is computed lazily from cumulative inflow minus amounts already released
(define-public (release-stx-to-recipient (beneficiary principal))
  (let (
    (recipient-data (unwrap! (map-get? recipient-registry beneficiary) ERR-RECIPIENT-NOT-REGISTERED))
    (claimable-amount (calculate-claimable-stx beneficiary))
  )
    (asserts! (not (var-get contract-suspended)) ERR-OPERATIONS-SUSPENDED)
    (asserts! (is-valid-beneficiary-address beneficiary) ERR-INVALID-RECIPIENT-ADDRESS)
    (asserts! (get is-active recipient-data) ERR-RECIPIENT-NOT-REGISTERED)
    (asserts! (> claimable-amount u0) ERR-NO-PENDING-DISTRIBUTION)
    (asserts! (>= (get-contract-stx-balance) claimable-amount) ERR-INSUFFICIENT-CONTRACT-BALANCE)
    (try! (as-contract (stx-transfer? claimable-amount tx-sender beneficiary)))
    (let (
      (updated-released
        (unwrap! (safe-add (get stx-already-released recipient-data) claimable-amount) ERR-ARITHMETIC-OVERFLOW))
      (updated-cumulative
        (unwrap! (safe-add (var-get cumulative-stx-distributed) claimable-amount) ERR-ARITHMETIC-OVERFLOW))
    )
      (map-set recipient-registry beneficiary (merge recipient-data { stx-already-released: updated-released }))
      (var-set cumulative-stx-distributed updated-cumulative)
      (ok claimable-amount)
    )
  )
)

;; Transfers the outstanding token entitlement for an approved SIP-010 token to a single beneficiary
(define-public (release-tokens-to-recipient (token-contract <fungible-token-trait>) (beneficiary principal))
  (let (
    (recipient-data (unwrap! (map-get? recipient-registry beneficiary) ERR-RECIPIENT-NOT-REGISTERED))
    (token-address (contract-of token-contract))
  )
    (asserts! (not (var-get contract-suspended)) ERR-OPERATIONS-SUSPENDED)
    (asserts! (is-valid-beneficiary-address beneficiary) ERR-INVALID-RECIPIENT-ADDRESS)
    (asserts! (get is-active recipient-data) ERR-RECIPIENT-NOT-REGISTERED)
    (asserts! (is-token-approved token-address) ERR-TOKEN-NOT-AUTHORIZED)
    (let (
      (claimable-token-amount (calculate-claimable-tokens token-address beneficiary))
      (prior-token-releases
        (default-to u0
          (map-get? token-distribution-ledger { token-contract: token-address, beneficiary: beneficiary }))
      )
    )
      (asserts! (> claimable-token-amount u0) ERR-NO-PENDING-DISTRIBUTION)
      (try! (as-contract (contract-call? token-contract transfer claimable-token-amount tx-sender beneficiary none)))
      (let (
        (updated-ledger-balance
          (unwrap! (safe-add prior-token-releases claimable-token-amount) ERR-ARITHMETIC-OVERFLOW))
        (updated-token-inflow
          (unwrap!
            (safe-add
              (default-to u0 (map-get? token-cumulative-inflow token-address))
              claimable-token-amount
            )
            ERR-ARITHMETIC-OVERFLOW
          )
        )
      )
        (map-set token-distribution-ledger
          { token-contract: token-address, beneficiary: beneficiary }
          updated-ledger-balance)
        (map-set token-cumulative-inflow token-address updated-token-inflow)
        (ok claimable-token-amount)
      )
    )
  )
)

;; Iterates over the first ten registered recipients and releases any pending STX to each
;; Recipients with no claimable balance are silently skipped rather than reverting the batch
(define-public (release-all-pending-stx)
  (begin
    (asserts! (not (var-get contract-suspended)) ERR-OPERATIONS-SUSPENDED)
    (asserts! (> (var-get aggregate-share-units) u0) ERR-NO-SHARES-REGISTERED)
    (fold process-recipient-at-index (list u0 u1 u2 u3 u4 u5 u6 u7 u8 u9) (ok u0))
  )
)

;; Toggles the operational suspension flag - pass true to suspend, false to resume
(define-public (set-suspension-status (suspend bool))
  (begin
    (asserts! (is-eq tx-sender contract-owner) ERR-UNAUTHORIZED-ACCESS)
    (var-set contract-suspended suspend)
    (ok true)
  )
)

;; Allows the owner to withdraw an arbitrary STX amount in emergency situations
;; Does not affect share accounting - intended solely for stuck-fund recovery
(define-public (emergency-withdraw-stx (withdrawal-amount uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) ERR-UNAUTHORIZED-ACCESS)
    (asserts! (<= withdrawal-amount (get-contract-stx-balance)) ERR-INSUFFICIENT-CONTRACT-BALANCE)
    (try! (as-contract (stx-transfer? withdrawal-amount tx-sender contract-owner)))
    (ok true)
  )
)

;; No-op entry point that confirms the contract is accepting payments when not suspended
;; STX balances increase via direct transfers; this function acts as a liveness guard
(define-read-only (receive-payment)
  (not (var-get contract-suspended))
)