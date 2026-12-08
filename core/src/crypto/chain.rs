//! The fork-check chain (`spec/sync-protocol.md` §"Fork check").
//!
//! A device keeps one 16-byte value over the run of its own ops in a
//! doc, advanced once per saved batch: `next = HMAC-SHA256(key, prev ‖
//! end ‖ batch)`, truncated. The value at op `n` stands for the peer's
//! whole run `1..n` as this device wrote it, so two different runs
//! under the same op ids (a device whose store went backwards and
//! carried on) have different values. The server stores the value
//! where it stands on each peer and compares for equality; it never
//! interprets one.
//!
//! The key is an HKDF subkey of the doc's DEK, so the server cannot
//! test guesses at a batch's content against the values it holds. The
//! batch bytes are the sealed WAL blob (nonce and ciphertext), which is
//! what is saved in the same write as the value: values are computed
//! once, at save time, and never recomputed from Loro's encoding.

use hkdf::hmac::{Hmac, KeyInit, Mac};
use monoplan_protocol::{Chain, EncryptedBlob};
use sha2::Sha256;
use zeroize::{Zeroize, ZeroizeOnDrop};

use super::{Result, kdf::hkdf_expand, secrets::Dek};

/// HKDF info string for the chain key.
pub const CHAIN_INFO: &[u8] = b"monoplan/chain/v1";

/// The per-doc key the chain is hashed under.
#[derive(Clone, Zeroize, ZeroizeOnDrop)]
pub struct ChainKey([u8; 32]);

impl std::fmt::Debug for ChainKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_tuple("ChainKey").field(&"<redacted>").finish()
    }
}

impl ChainKey {
    pub fn derive(dek: &Dek) -> Result<Self> {
        Ok(Self(hkdf_expand(dek.as_bytes(), CHAIN_INFO)?))
    }

    /// The chain value after saving `batch`, which takes the peer's
    /// run from `prev` to `end` ops. Fields are length-framed so no two
    /// inputs hash the same bytes.
    pub fn advance(&self, prev: &Chain, end: i32, batch: &EncryptedBlob) -> Chain {
        let mut mac =
            Hmac::<Sha256>::new_from_slice(&self.0).expect("HMAC takes a key of any length");
        mac.update(&prev.0);
        mac.update(&end.to_le_bytes());
        mac.update(&(batch.nonce.len() as u64).to_le_bytes());
        mac.update(&batch.nonce);
        mac.update(&batch.ciphertext);
        let full = mac.finalize().into_bytes();
        let mut out = [0u8; 16];
        out.copy_from_slice(&full[..16]);
        Chain(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn blob(seed: u8) -> EncryptedBlob {
        EncryptedBlob {
            nonce: vec![seed; 24],
            ciphertext: vec![seed; 40],
        }
    }

    #[test]
    fn chain_depends_on_key_predecessor_position_and_batch() {
        let dek = Dek::generate();
        let key = ChainKey::derive(&dek).unwrap();
        let a = key.advance(&Chain::EMPTY, 3, &blob(1));
        // Deterministic for the same inputs.
        assert_eq!(a, key.advance(&Chain::EMPTY, 3, &blob(1)));
        assert_ne!(a, Chain::EMPTY);
        // Any one input changed changes the value.
        assert_ne!(a, key.advance(&Chain::EMPTY, 3, &blob(2)));
        assert_ne!(a, key.advance(&Chain::EMPTY, 4, &blob(1)));
        assert_ne!(a, key.advance(&a, 3, &blob(1)));
        let other = ChainKey::derive(&Dek::generate()).unwrap();
        assert_ne!(a, other.advance(&Chain::EMPTY, 3, &blob(1)));
    }

    #[test]
    fn nonce_and_ciphertext_are_framed_apart() {
        let key = ChainKey::derive(&Dek::generate()).unwrap();
        let x = EncryptedBlob {
            nonce: vec![1, 2],
            ciphertext: vec![3],
        };
        let y = EncryptedBlob {
            nonce: vec![1],
            ciphertext: vec![2, 3],
        };
        assert_ne!(
            key.advance(&Chain::EMPTY, 1, &x),
            key.advance(&Chain::EMPTY, 1, &y)
        );
    }
}
