;; Corridor - Cross-border Remittance Escrow
;; Funds lock on the send side and release on the receive side
;; only after FX conversion confirms via an authorized oracle.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-OWNER          (err u100))
(define-constant ERR-NOT-ORACLE         (err u101))
(define-constant ERR-NOT-SENDER         (err u102))
(define-constant ERR-NOT-RECIPIENT      (err u103))
(define-constant ERR-TRANSFER-NOT-FOUND (err u104))
(define-constant ERR-INVALID-STATE      (err u105))
(define-constant ERR-INSUFFICIENT-FUNDS (err u106))
(define-constant ERR-EXPIRED            (err u107))
(define-constant ERR-NOT-EXPIRED        (err u108))
(define-constant ERR-ZERO-AMOUNT        (err u109))
(define-constant ERR-ORACLE-EXISTS      (err u110))
(define-constant ERR-ORACLE-NOT-FOUND   (err u111))
(define-constant ERR-INVALID-FX-RATE    (err u112))
(define-constant ERR-SELF-TRANSFER      (err u113))
(define-constant ERR-FEE-TOO-HIGH       (err u114))

;; Transfer lifecycle states
(define-constant STATE-LOCKED    u1)   ;; Funds escrowed, awaiting FX confirmation
(define-constant STATE-CONFIRMED u2)   ;; FX rate confirmed by oracle, ready to release
(define-constant STATE-RELEASED  u3)   ;; Funds released to recipient
(define-constant STATE-CANCELLED u4)   ;; Cancelled and refunded to sender
(define-constant STATE-DISPUTED  u5)   ;; Under dispute resolution

;; Expiry window: ~7 days at ~10 min per block
(define-constant DEFAULT-EXPIRY-BLOCKS u1008)

;; Fee denominator (basis points: 100 = 1%)
(define-constant FEE-DENOM u10000)

;; Maximum protocol fee: 2%
(define-constant MAX-FEE-BPS u200)

;; FX rate precision: rates are stored as (rate * 1e6)
;; e.g. 1 USD = 1.25 EUR => stored as 1250000
(define-constant FX-PRECISION u1000000)

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var next-transfer-id uint u1)
(define-data-var protocol-fee-bps uint u30)     ;; 0.3% default
(define-data-var treasury principal CONTRACT-OWNER)
(define-data-var total-locked-stx uint u0)
(define-data-var total-released-stx uint u0)
(define-data-var total-fees-collected uint u0)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; Authorized FX oracles
(define-map oracles
  { oracle: principal }
  {
    active:       bool,
    name:         (string-ascii 64),
    added-at:     uint,
    submissions:  uint
  }
)

;; Core transfer record
(define-map transfers
  { id: uint }
  {
    sender:            principal,
    recipient:         principal,
    amount-stx:        uint,       ;; Amount locked in microSTX
    fee-stx:           uint,       ;; Protocol fee in microSTX
    net-amount-stx:    uint,       ;; Amount after fee
    source-currency:   (string-ascii 8),
    target-currency:   (string-ascii 8),
    fx-rate:           uint,       ;; Confirmed rate * FX-PRECISION
    converted-amount:  uint,       ;; target-currency units * FX-PRECISION
    state:             uint,
    created-at:        uint,       ;; stacks-block-height at creation
    expires-at:        uint,       ;; stacks-block-height for expiry
    confirmed-at:      uint,       ;; stacks-block-height of FX confirmation
    released-at:       uint,       ;; stacks-block-height of release
    oracle:            (optional principal),
    memo:              (string-ascii 128)
  }
)

;; Sender index: sender principal => list of transfer IDs (last 20)
(define-map sender-transfers
  { sender: principal }
  { ids: (list 20 uint) }
)

;; Recipient index
(define-map recipient-transfers
  { recipient: principal }
  { ids: (list 20 uint) }
)

;; Dispute records
(define-map disputes
  { transfer-id: uint }
  {
    raised-by:   principal,
    reason:      (string-ascii 256),
    raised-at:   uint,
    resolved:    bool,
    resolution:  (string-ascii 256),
    resolved-at: uint
  }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

(define-private (is-contract-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (is-authorized-oracle (oracle principal))
  (match (map-get? oracles { oracle: oracle })
    entry (get active entry)
    false
  )
)

(define-private (calculate-fee (amount uint) (fee-bps uint))
  (/ (* amount fee-bps) FEE-DENOM)
)

(define-private (append-to-list (existing (list 20 uint)) (new-id uint))
  ;; Append new-id; if at capacity, drop the oldest (head) entry first
  (let ((len (len existing)))
    (if (< len u20)
      (unwrap-panic (as-max-len? (append existing new-id) u20))
      (let ((trimmed (unwrap-panic (as-max-len?
                        (concat
                          (unwrap-panic (slice? existing u1 u20))
                          (list new-id))
                        u20))))
        trimmed
      )
    )
  )
)

(define-private (update-sender-index (sender principal) (id uint))
  (let ((current (default-to { ids: (list) }
                   (map-get? sender-transfers { sender: sender }))))
    (map-set sender-transfers
      { sender: sender }
      { ids: (append-to-list (get ids current) id) }
    )
  )
)

(define-private (update-recipient-index (recipient principal) (id uint))
  (let ((current (default-to { ids: (list) }
                   (map-get? recipient-transfers { recipient: recipient }))))
    (map-set recipient-transfers
      { recipient: recipient }
      { ids: (append-to-list (get ids current) id) }
    )
  )
)

;; ============================================================
;; ORACLE MANAGEMENT (owner only)
;; ============================================================

(define-public (add-oracle (oracle principal) (name (string-ascii 64)))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-OWNER)
    (asserts! (is-none (map-get? oracles { oracle: oracle })) ERR-ORACLE-EXISTS)
    (map-set oracles
      { oracle: oracle }
      {
        active:      true,
        name:        name,
        added-at:    stacks-block-height,
        submissions: u0
      }
    )
    (print { event: "oracle-added", oracle: oracle, name: name })
    (ok true)
  )
)

(define-public (deactivate-oracle (oracle principal))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-OWNER)
    (let ((entry (unwrap! (map-get? oracles { oracle: oracle }) ERR-ORACLE-NOT-FOUND)))
      (map-set oracles
        { oracle: oracle }
        (merge entry { active: false })
      )
    )
    (print { event: "oracle-deactivated", oracle: oracle })
    (ok true)
  )
)

(define-public (reactivate-oracle (oracle principal))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-OWNER)
    (let ((entry (unwrap! (map-get? oracles { oracle: oracle }) ERR-ORACLE-NOT-FOUND)))
      (map-set oracles
        { oracle: oracle }
        (merge entry { active: true })
      )
    )
    (print { event: "oracle-reactivated", oracle: oracle })
    (ok true)
  )
)

;; ============================================================
;; PROTOCOL CONFIGURATION (owner only)
;; ============================================================

(define-public (set-protocol-fee (fee-bps uint))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-OWNER)
    (asserts! (<= fee-bps MAX-FEE-BPS) ERR-FEE-TOO-HIGH)
    (var-set protocol-fee-bps fee-bps)
    (print { event: "fee-updated", fee-bps: fee-bps })
    (ok true)
  )
)

(define-public (set-treasury (new-treasury principal))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-OWNER)
    (var-set treasury new-treasury)
    (print { event: "treasury-updated", treasury: new-treasury })
    (ok true)
  )
)

;; ============================================================
;; CORE: LOCK FUNDS (SEND SIDE)
;; ============================================================

;; Sender locks STX in escrow, specifying source and target currencies.
;; amount-stx: gross amount including the protocol fee (microSTX).
;; expiry-blocks: optional custom expiry; defaults to DEFAULT-EXPIRY-BLOCKS.
(define-public (lock-transfer
    (recipient         principal)
    (amount-stx        uint)
    (source-currency   (string-ascii 8))
    (target-currency   (string-ascii 8))
    (memo              (string-ascii 128))
    (expiry-blocks     (optional uint)))
  (let (
    (id          (var-get next-transfer-id))
    (fee-bps     (var-get protocol-fee-bps))
    (fee         (calculate-fee amount-stx fee-bps))
    (net-amount  (- amount-stx fee))
    (expiry      (+ stacks-block-height
                    (default-to DEFAULT-EXPIRY-BLOCKS expiry-blocks)))
  )
    ;; Validations
    (asserts! (> amount-stx u0)                   ERR-ZERO-AMOUNT)
    (asserts! (not (is-eq tx-sender recipient))   ERR-SELF-TRANSFER)
    (asserts! (> net-amount u0)                   ERR-INSUFFICIENT-FUNDS)

    ;; Transfer STX from sender to this contract
    (try! (stx-transfer? amount-stx tx-sender (as-contract tx-sender)))

    ;; Record the transfer
    (map-set transfers
      { id: id }
      {
        sender:           tx-sender,
        recipient:        recipient,
        amount-stx:       amount-stx,
        fee-stx:          fee,
        net-amount-stx:   net-amount,
        source-currency:  source-currency,
        target-currency:  target-currency,
        fx-rate:          u0,
        converted-amount: u0,
        state:            STATE-LOCKED,
        created-at:       stacks-block-height,
        expires-at:       expiry,
        confirmed-at:     u0,
        released-at:      u0,
        oracle:           none,
        memo:             memo
      }
    )

    ;; Update indexes
    (update-sender-index    tx-sender  id)
    (update-recipient-index recipient  id)

    ;; Update global accounting
    (var-set next-transfer-id  (+ id u1))
    (var-set total-locked-stx  (+ (var-get total-locked-stx) amount-stx))

    (print {
      event:           "transfer-locked",
      id:              id,
      sender:          tx-sender,
      recipient:       recipient,
      amount-stx:      amount-stx,
      fee-stx:         fee,
      net-amount-stx:  net-amount,
      source-currency: source-currency,
      target-currency: target-currency,
      expires-at:      expiry,
      memo:            memo
    })
    (ok id)
  )
)

;; ============================================================
;; CORE: CONFIRM FX RATE (ORACLE)
;; ============================================================

;; An authorized oracle submits the confirmed FX rate for a locked transfer.
;; fx-rate: rate * FX-PRECISION (e.g. 1 STX = 1.25 EUR => 1250000)
(define-public (confirm-fx-rate (transfer-id uint) (fx-rate uint))
  (let (
    (transfer (unwrap! (map-get? transfers { id: transfer-id })
                       ERR-TRANSFER-NOT-FOUND))
  )
    ;; Validations
    (asserts! (is-authorized-oracle tx-sender) ERR-NOT-ORACLE)
    (asserts! (is-eq (get state transfer) STATE-LOCKED) ERR-INVALID-STATE)
    (asserts! (< stacks-block-height (get expires-at transfer)) ERR-EXPIRED)
    (asserts! (> fx-rate u0) ERR-INVALID-FX-RATE)

    ;; Calculate converted amount (net-amount-stx * fx-rate / FX-PRECISION)
    (let ((converted (/ (* (get net-amount-stx transfer) fx-rate) FX-PRECISION)))

      ;; Update transfer to CONFIRMED
      (map-set transfers
        { id: transfer-id }
        (merge transfer {
          state:            STATE-CONFIRMED,
          fx-rate:          fx-rate,
          converted-amount: converted,
          confirmed-at:     stacks-block-height,
          oracle:           (some tx-sender)
        })
      )

      ;; Increment oracle submission counter
      (let ((oracle-entry (unwrap! (map-get? oracles { oracle: tx-sender })
                                   ERR-ORACLE-NOT-FOUND)))
        (map-set oracles
          { oracle: tx-sender }
          (merge oracle-entry { submissions: (+ (get submissions oracle-entry) u1) })
        )
      )

      (print {
        event:            "fx-confirmed",
        transfer-id:      transfer-id,
        oracle:           tx-sender,
        fx-rate:          fx-rate,
        converted-amount: converted
      })
      (ok converted)
    )
  )
)

;; ============================================================
;; CORE: RELEASE FUNDS (RECEIVE SIDE)
;; ============================================================

;; Release the net STX amount to the recipient after FX confirmation.
;; Can be called by the recipient or the contract owner (for automation).
(define-public (release-transfer (transfer-id uint))
  (let (
    (transfer (unwrap! (map-get? transfers { id: transfer-id })
                       ERR-TRANSFER-NOT-FOUND))
  )
    ;; Validations
    (asserts! (or (is-eq tx-sender (get recipient transfer))
                  (is-contract-owner))
              ERR-NOT-RECIPIENT)
    (asserts! (is-eq (get state transfer) STATE-CONFIRMED) ERR-INVALID-STATE)
    (asserts! (< stacks-block-height (get expires-at transfer)) ERR-EXPIRED)

    (let (
      (net-amount  (get net-amount-stx transfer))
      (fee         (get fee-stx transfer))
      (recipient   (get recipient transfer))
      (treas       (var-get treasury))
    )
      ;; Pay recipient net amount
      (try! (as-contract (stx-transfer? net-amount tx-sender recipient)))

      ;; Pay fee to treasury (if non-zero)
      (if (> fee u0)
        (try! (as-contract (stx-transfer? fee tx-sender treas)))
        true
      )

      ;; Update state
      (map-set transfers
        { id: transfer-id }
        (merge transfer {
          state:       STATE-RELEASED,
          released-at: stacks-block-height
        })
      )

      ;; Update global accounting
      (var-set total-released-stx   (+ (var-get total-released-stx)   net-amount))
      (var-set total-fees-collected (+ (var-get total-fees-collected)  fee))

      (print {
        event:       "transfer-released",
        transfer-id: transfer-id,
        recipient:   recipient,
        net-amount:  net-amount,
        fee-stx:     fee
      })
      (ok true)
    )
  )
)

;; ============================================================
;; CORE: CANCEL / REFUND (SEND SIDE)
;; ============================================================

;; Sender may cancel while the transfer is still in LOCKED state (not yet confirmed).
(define-public (cancel-transfer (transfer-id uint))
  (let (
    (transfer (unwrap! (map-get? transfers { id: transfer-id })
                       ERR-TRANSFER-NOT-FOUND))
  )
    ;; Only the sender or owner can cancel
    (asserts! (or (is-eq tx-sender (get sender transfer))
                  (is-contract-owner))
              ERR-NOT-SENDER)
    ;; Can only cancel from LOCKED state
    (asserts! (is-eq (get state transfer) STATE-LOCKED) ERR-INVALID-STATE)

    (let ((amount-stx (get amount-stx transfer))
          (sender     (get sender    transfer)))
      ;; Refund full amount (including fee, since service was not rendered)
      (try! (as-contract (stx-transfer? amount-stx tx-sender sender)))

      ;; Update state
      (map-set transfers
        { id: transfer-id }
        (merge transfer { state: STATE-CANCELLED })
      )

      (print {
        event:       "transfer-cancelled",
        transfer-id: transfer-id,
        sender:      sender,
        refunded:    amount-stx
      })
      (ok true)
    )
  )
)

;; ============================================================
;; CORE: CLAIM EXPIRED REFUND
;; ============================================================

;; After the expiry block, the sender can reclaim their funds
;; if the transfer was never confirmed or released.
(define-public (claim-expired-refund (transfer-id uint))
  (let (
    (transfer (unwrap! (map-get? transfers { id: transfer-id })
                       ERR-TRANSFER-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender (get sender transfer)) ERR-NOT-SENDER)
    ;; Must be in LOCKED or CONFIRMED state (released/cancelled/disputed are final)
    (asserts! (or (is-eq (get state transfer) STATE-LOCKED)
                  (is-eq (get state transfer) STATE-CONFIRMED))
              ERR-INVALID-STATE)
    (asserts! (>= stacks-block-height (get expires-at transfer)) ERR-NOT-EXPIRED)

    (let ((amount-stx (get amount-stx transfer))
          (sender     (get sender    transfer)))
      (try! (as-contract (stx-transfer? amount-stx tx-sender sender)))

      (map-set transfers
        { id: transfer-id }
        (merge transfer { state: STATE-CANCELLED })
      )

      (print {
        event:       "expired-refund-claimed",
        transfer-id: transfer-id,
        sender:      sender,
        refunded:    amount-stx
      })
      (ok true)
    )
  )
)

;; ============================================================
;; DISPUTE MANAGEMENT
;; ============================================================

;; Recipient or sender may raise a dispute on a LOCKED or CONFIRMED transfer.
(define-public (raise-dispute
    (transfer-id uint)
    (reason (string-ascii 256)))
  (let (
    (transfer (unwrap! (map-get? transfers { id: transfer-id })
                       ERR-TRANSFER-NOT-FOUND))
  )
    (asserts! (or (is-eq tx-sender (get sender    transfer))
                  (is-eq tx-sender (get recipient transfer)))
              ERR-NOT-SENDER)
    (asserts! (or (is-eq (get state transfer) STATE-LOCKED)
                  (is-eq (get state transfer) STATE-CONFIRMED))
              ERR-INVALID-STATE)
    (asserts! (is-none (map-get? disputes { transfer-id: transfer-id }))
              ERR-INVALID-STATE)

    (map-set transfers
      { id: transfer-id }
      (merge transfer { state: STATE-DISPUTED })
    )

    (map-set disputes
      { transfer-id: transfer-id }
      {
        raised-by:   tx-sender,
        reason:      reason,
        raised-at:   stacks-block-height,
        resolved:    false,
        resolution:  "",
        resolved-at: u0
      }
    )

    (print {
      event:       "dispute-raised",
      transfer-id: transfer-id,
      raised-by:   tx-sender,
      reason:      reason
    })
    (ok true)
  )
)

;; Owner resolves a dispute, choosing to release to recipient or refund to sender.
;; release: true = pay recipient; false = refund sender
(define-public (resolve-dispute
    (transfer-id uint)
    (release     bool)
    (resolution  (string-ascii 256)))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-OWNER)
    (let (
      (transfer (unwrap! (map-get? transfers { id: transfer-id })
                         ERR-TRANSFER-NOT-FOUND))
      (dispute  (unwrap! (map-get? disputes { transfer-id: transfer-id })
                         ERR-TRANSFER-NOT-FOUND))
    )
      (asserts! (is-eq (get state transfer) STATE-DISPUTED) ERR-INVALID-STATE)
      (asserts! (not (get resolved dispute)) ERR-INVALID-STATE)

      (let (
        (net-amount  (get net-amount-stx transfer))
        (fee         (get fee-stx        transfer))
        (sender      (get sender         transfer))
        (recipient   (get recipient      transfer))
        (treas       (var-get treasury))
      )
        (if release
          (begin
            ;; Release to recipient + fee to treasury
            (try! (as-contract (stx-transfer? net-amount tx-sender recipient)))
            (if (> fee u0)
              (try! (as-contract (stx-transfer? fee tx-sender treas)))
              true
            )
            (var-set total-released-stx   (+ (var-get total-released-stx)   net-amount))
            (var-set total-fees-collected (+ (var-get total-fees-collected)  fee))
            (map-set transfers { id: transfer-id }
              (merge transfer { state: STATE-RELEASED, released-at: stacks-block-height }))
          )
          (begin
            ;; Full refund to sender
            (try! (as-contract (stx-transfer? (get amount-stx transfer) tx-sender sender)))
            (map-set transfers { id: transfer-id }
              (merge transfer { state: STATE-CANCELLED }))
          )
        )

        ;; Mark dispute resolved
        (map-set disputes
          { transfer-id: transfer-id }
          (merge dispute {
            resolved:    true,
            resolution:  resolution,
            resolved-at: stacks-block-height
          })
        )

        (print {
          event:       "dispute-resolved",
          transfer-id: transfer-id,
          released:    release,
          resolution:  resolution
        })
        (ok true)
      )
    )
  )
)

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

(define-read-only (get-transfer (transfer-id uint))
  (map-get? transfers { id: transfer-id })
)

(define-read-only (get-transfer-state (transfer-id uint))
  (match (map-get? transfers { id: transfer-id })
    t (ok (get state t))
    ERR-TRANSFER-NOT-FOUND
  )
)

(define-read-only (get-oracle-info (oracle principal))
  (map-get? oracles { oracle: oracle })
)

(define-read-only (is-oracle-active (oracle principal))
  (is-authorized-oracle oracle)
)

(define-read-only (get-sender-transfers (sender principal))
  (default-to { ids: (list) }
    (map-get? sender-transfers { sender: sender }))
)

(define-read-only (get-recipient-transfers (recipient principal))
  (default-to { ids: (list) }
    (map-get? recipient-transfers { recipient: recipient }))
)

(define-read-only (get-dispute (transfer-id uint))
  (map-get? disputes { transfer-id: transfer-id })
)

(define-read-only (get-protocol-fee-bps)
  (var-get protocol-fee-bps)
)

(define-read-only (get-treasury)
  (var-get treasury)
)

(define-read-only (get-next-transfer-id)
  (var-get next-transfer-id)
)

(define-read-only (get-protocol-stats)
  {
    total-locked-stx:     (var-get total-locked-stx),
    total-released-stx:   (var-get total-released-stx),
    total-fees-collected: (var-get total-fees-collected),
    total-transfers:      (- (var-get next-transfer-id) u1)
  }
)

;; Preview the fee and net amount for a given gross amount.
(define-read-only (preview-transfer (amount-stx uint))
  (let (
    (fee-bps    (var-get protocol-fee-bps))
    (fee        (calculate-fee amount-stx fee-bps))
    (net-amount (- amount-stx fee))
  )
    {
      gross-amount: amount-stx,
      fee-bps:      fee-bps,
      fee-stx:      fee,
      net-amount:   net-amount
    }
  )
)

;; Preview converted amount given a net STX amount and an FX rate.
(define-read-only (preview-conversion (net-stx uint) (fx-rate uint))
  (/ (* net-stx fx-rate) FX-PRECISION)
)

;; Check whether a specific transfer has expired.
(define-read-only (is-transfer-expired (transfer-id uint))
  (match (map-get? transfers { id: transfer-id })
    t (>= stacks-block-height (get expires-at t))
    false
  )
)
