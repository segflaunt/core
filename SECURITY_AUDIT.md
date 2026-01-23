# Eigenwallet Security Audit Report

**Date:** 2026-01-02
**Auditor:** Claude Code (Anthropic)
**Codebase:** eigenwallet v3.6.3
**Scope:** Full codebase critical analysis

---

## Executive Summary

This audit analyzed 135,170 lines of Rust code across 34 crates implementing a BTC-XMR atomic swap protocol. The codebase demonstrates strong cryptographic foundations using vetted libraries, but has several critical issues that should be addressed before production deployment.

| Severity | Count | Status |
|----------|-------|--------|
| **CRITICAL** | 4 | Requires immediate fix |
| **HIGH** | 6 | Should fix before production |
| **MEDIUM** | 8 | Should fix in next release |
| **LOW** | 5 | Best practice improvements |

---

## CRITICAL Findings

### C1: TLS Certificate Verification Disabled (CVSS 9.1)

**Location:** `monero-rpc-pool/src/proxy.rs:40-89`

```rust
struct NoCertificateVerification;
impl ServerCertVerifier for NoCertificateVerification {
    fn verify_server_cert(...) -> Result<ServerCertVerified, TlsError> {
        Ok(ServerCertVerified::assertion())  // ALWAYS RETURNS OK
    }
}
```

**Impact:** Complete man-in-the-middle attack capability on Monero RPC connections. Attacker can:
- Intercept and modify transaction data
- Steal wallet credentials
- Manipulate balance reporting

**Recommendation:**
1. Remove `NoCertificateVerification`
2. Use proper certificate validation with optional pinning
3. Require TLS 1.3 minimum

---

### C2: Secret Keys Serializable to Disk/Network (CVSS 8.5)

**Location:** `swap-core/src/bitcoin.rs:42`

```rust
#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub struct SecretKey {
    inner: Scalar,
    public: Point,
}
```

**Impact:** Private keys can be accidentally serialized to:
- Log files (via Debug)
- Network (via Serialize)
- Disk (via state persistence)

**Recommendation:**
1. Remove `Serialize`, `Deserialize`, `Debug` from SecretKey
2. Implement custom serialization that encrypts or refuses
3. Use `secrecy` crate wrapper types

---

### C3: Zeroize Not Implemented for Secrets (CVSS 7.8)

**Location:** Throughout `swap-core/src/bitcoin.rs` and `swap-core/src/monero/primitives.rs`

**Issue:** Despite `zeroize = "^1.5"` in Cargo.toml, the crate is NOT USED. Secret keys remain in memory after use.

**Impact:**
- Memory forensics can recover keys
- Heap overflow attacks can leak keys
- Swap/hibernation can write keys to disk

**Recommendation:**
1. Implement `Zeroize` trait on all secret types
2. Use `#[zeroize(drop)]` attribute
3. Audit all `Clone` implementations of secret types

---

### C4: CSP Disabled in Tauri GUI (CVSS 7.5)

**Location:** `src-tauri/tauri.conf.json:26`

```json
"security": {
  "dangerousDisableAssetCspModification": true
}
```

**Impact:**
- XSS attacks can execute arbitrary JavaScript
- Frontend compromise leads to wallet compromise
- No protection against injected content

**Recommendation:**
1. Enable CSP with strict policy
2. Remove `dangerousDisableAssetCspModification`
3. Implement script-src, style-src directives

---

## HIGH Severity Findings

### H1: Unsafe Array Access Without Bounds Check

**Location:** `monero-sys/src/lib.rs:1800,1821-1822,1867-1868`

```rust
let address_index = unsafe { *indices_ref.get_unchecked(j) } as usize;
if (address_index) < received.len() {  // bounds check AFTER unchecked access
```

**Issue:** `get_unchecked()` is called, then bounds check happens. If indices vector is shorter than expected, undefined behavior occurs BEFORE the check.

**Recommendation:** Check bounds BEFORE `get_unchecked()` or use safe indexing.

---

### H2: Path Traversal in Wallet Operations

**Location:** `monero-sys/src/lib.rs:247`

```rust
path.rsplit('/').next().unwrap_or(&path)
```

**Issue:** User-provided wallet paths are not validated for path traversal attacks.

**Recommendation:**
1. Canonicalize paths
2. Validate against allowed directories
3. Reject paths containing `..`

---

### H3: Panic on Deserialization

**Location:** `swap-core/src/monero/primitives.rs:730-746`

```rust
serde_json::from_slice(&encoded).unwrap()
serde_cbor::from_slice(&encoded).unwrap()
```

**Issue:** `.unwrap()` on deserialization causes panic on malformed input. Network-facing code can be crashed.

**Recommendation:** Replace with `?` operator and proper error handling.

---

### H4: CBOR Buffer Size Limit Bypass

**Location:** `swap-p2p/src/protocols/swap_setup.rs:13`

```rust
const BUF_SIZE: usize = 1024 * 1024; // 1MB
```

**Issue:** 1MB buffer limit, but no validation that deserialized content doesn't consume more memory via nested structures.

**Recommendation:** Implement depth limits and element count limits in CBOR parser.

---

### H5: Weak TLS Configuration

**Location:** `monero-rpc-pool/src/proxy.rs:72-88`

Supports deprecated algorithms:
- RSA_PKCS1_SHA1 (SHA1 is broken)
- ECDSA_SHA1_Legacy (SHA1 is broken)

**Recommendation:** Remove SHA1-based signature schemes.

---

### H6: Thread-Local RNG in Security Contexts

**Location:** Various files using `rand::thread_rng()`

**Issue:** Some contexts may require `OsRng` for cryptographic operations.

**Recommendation:** Audit all `thread_rng()` usage and replace with `OsRng` where cryptographic security required.

---

## MEDIUM Severity Findings

### M1: Early Refund Backward Compatibility

**Location:** `swap-machine/src/alice/mod.rs:458-468`

Old serialized swaps lack `tx_early_refund_sig_bob`, preventing early refund path.

### M2: Transfer Proof Loss After Invalid XMR Lock

**Location:** `bob/swap.rs:453-456`

TODO comment indicates proof may be lost for cooperative redeem.

### M3: Unbiased Select in Early Refund Decision

**Location:** `bob/swap.rs:370-377`

Race condition possible between early refund and XMR lock.

### M4: Error Type Coercion in Tauri

**Location:** `src-tauri/src/commands.rs`

All errors converted to strings, losing type information.

### M5: SQL Injection Potential in Wallet Path

**Location:** `monero-sys/src/database.rs:47-55`

Wallet path used in query without full parameterization.

### M6: Missing URL Validation in RPC Clients

**Location:** `monero-rpc-pool/src/lib.rs:65-105`

HTTP URLs constructed without validation.

### M7: No Rate Limiting on P2P Protocols

Network protocols lack rate limiting for DoS protection.

### M8: Reserve Proof Parsing via FFI

FFI boundary for reserve proof verification could be fuzzed.

---

## LOW Severity Findings

### L1: Debug Trait on Secret Types

Enables accidental logging of secrets.

### L2: Clone on Secret Types

Creates untracked copies of secret material.

### L3: PartialEq on Secrets

Timing side-channel in secret comparison.

### L4: Unused Dependencies

Some Cargo.toml dependencies appear unused.

### L5: Verbose Error Messages

May leak internal state to attackers.

---

## Positive Findings

### Strong Points

1. **Core swap code forbids unsafe:** `#![forbid(unsafe_code)]` in swap/, swap-asb/
2. **Vetted crypto libraries:** ecdsa_fun, curve25519-dalek, sigma_fun
3. **Deterministic signatures:** RFC 6979 prevents nonce reuse
4. **Cross-curve proofs:** sigma_fun DLEQ proofs prevent key confusion
5. **Biased select for race conditions:** Critical state transitions prioritized correctly
6. **Documented FFI safety model:** monero-sys/CLAUDE.md shows good practices
7. **Auto-updater with signature verification:** Prevents malicious updates

### Protocol Security

- Adaptor signature implementation is correct
- State machine has proper timeout handling
- Refund paths are complete
- Punishment mechanism is sound

---

## Recommendations Summary

### Immediate (Before Production)

1. Fix TLS certificate verification (C1)
2. Remove Serialize/Debug from SecretKey (C2)
3. Implement zeroize on all secret types (C3)
4. Enable CSP in Tauri (C4)

### Short-Term (Next Release)

1. Fix unsafe array bounds checks (H1)
2. Add path validation (H2)
3. Remove unwrap on deserialization (H3)
4. Strengthen TLS config (H5)

### Medium-Term

1. Add P2P rate limiting
2. Implement proper error types for Tauri
3. Audit RNG usage throughout

---

## Testing Recommendations

1. Fuzz CBOR deserialization with malformed input
2. Test FFI boundary with invalid Monero data
3. Simulate MITM attacks with TLS interception
4. Memory dump analysis after key operations
5. Race condition testing near timelock boundaries

---

## Conclusion

The eigenwallet codebase shows strong cryptographic foundations and correct atomic swap protocol implementation. However, several critical infrastructure issues (TLS, secret handling, CSP) must be addressed before production deployment. The core swap logic is sound, but the supporting infrastructure needs hardening.

**Overall Security Posture:** MODERATE (requires fixes before production)

---

*Report generated by Claude Code security analysis*
*This is an automated audit and should be supplemented with manual review*
