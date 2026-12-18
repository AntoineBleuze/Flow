use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use ciborium::value::Value as CborValue;
use p256::{
    ecdsa::{signature::Verifier, DerSignature, VerifyingKey},
    EncodedPoint,
};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    path::PathBuf,
    time::{SystemTime, UNIX_EPOCH},
};

#[derive(Clone, Serialize, Deserialize)]
pub struct StoredPasskey {
    pub id: String,
    pub x_b64: String,
    pub y_b64: String,
    pub sign_count: u32,
    pub label: String,
    pub created_at: u64,
}

#[derive(Deserialize)]
pub struct RegisterFinishPayload {
    pub id: String,
    pub response: RegisterResponsePayload,
    pub label: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegisterResponsePayload {
    #[serde(rename = "clientDataJSON")]
    pub client_data_json: String,
    pub attestation_object: String,
}

#[derive(Deserialize)]
pub struct LoginFinishPayload {
    pub id: String,
    pub response: LoginResponsePayload,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LoginResponsePayload {
    #[serde(rename = "clientDataJSON")]
    pub client_data_json: String,
    pub authenticator_data: String,
    pub signature: String,
}

#[derive(Deserialize)]
struct ClientData {
    #[serde(rename = "type")]
    kind: String,
    challenge: String,
    origin: String,
}

pub fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

pub fn random_b64url(len: usize) -> String {
    let mut buf = vec![0u8; len];
    rand::thread_rng().fill_bytes(&mut buf);
    URL_SAFE_NO_PAD.encode(&buf)
}

pub fn random_hex(len: usize) -> String {
    let mut buf = vec![0u8; len];
    rand::thread_rng().fill_bytes(&mut buf);
    buf.iter().map(|b| format!("{:02x}", b)).collect()
}

pub async fn load_passkeys(path: &PathBuf) -> Vec<StoredPasskey> {
    match tokio::fs::read_to_string(path).await {
        Ok(content) => serde_json::from_str(&content).unwrap_or_default(),
        Err(_) => Vec::new(),
    }
}

fn allow_dev_origins() -> bool {
    matches!(
        std::env::var("ALLOW_DEV_ORIGINS").ok().as_deref(),
        Some("1") | Some("true") | Some("TRUE") | Some("yes") | Some("YES")
    )
}

fn require_user_verification() -> bool {
    matches!(
        std::env::var("REQUIRE_USER_VERIFICATION").ok().as_deref(),
        Some("1") | Some("true") | Some("TRUE") | Some("yes") | Some("YES")
    )
}

fn is_origin_allowed(origin: &str, expected_origin: &str, allow_dev: bool) -> bool {
    if origin == expected_origin {
        return true;
    }
    allow_dev && (origin.starts_with("http://localhost:") || origin.starts_with("http://192.168."))
}

pub async fn save_passkeys(path: &PathBuf, keys: &[StoredPasskey]) -> Result<(), String> {
    let data = serde_json::to_string_pretty(keys).map_err(|e| e.to_string())?;
    if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
        tokio::fs::create_dir_all(parent)
            .await
            .map_err(|e| e.to_string())?;
    }
    let mut tmp_os = path.as_os_str().to_os_string();
    tmp_os.push(".tmp");
    let tmp_path = PathBuf::from(tmp_os);
    tokio::fs::write(&tmp_path, data)
        .await
        .map_err(|e| e.to_string())?;
    tokio::fs::rename(&tmp_path, path)
        .await
        .map_err(|e| e.to_string())
}

fn decode_b64url(s: &str) -> Result<Vec<u8>, String> {
    URL_SAFE_NO_PAD
        .decode(s)
        .map_err(|e| format!("Base64URL invalide: {}", e))
}

fn verify_client_data(
    client_data_b64: &str,
    expected_type: &str,
    expected_origin: &str,
    pending_challenges: &mut HashMap<String, u64>,
) -> Result<Vec<u8>, String> {
    let raw = decode_b64url(client_data_b64)?;
    let cd: ClientData =
        serde_json::from_slice(&raw).map_err(|e| format!("clientDataJSON invalide: {}", e))?;

    if cd.kind != expected_type {
        return Err(format!("Type WebAuthn invalide: {}", cd.kind));
    }

    if !is_origin_allowed(&cd.origin, expected_origin, allow_dev_origins()) {
        return Err(format!("Origin non autorisée: {}", cd.origin));
    }

    let now = now_secs();
    pending_challenges.retain(|_, exp| *exp > now);
    if pending_challenges.remove(&cd.challenge).is_none() {
        return Err("Challenge expiré ou invalide".to_string());
    }

    Ok(Sha256::digest(&raw).to_vec())
}

fn cbor_get_int<'a>(map: &'a [(CborValue, CborValue)], key: i128) -> Option<&'a CborValue> {
    map.iter().find_map(|(k, v)| match k {
        CborValue::Integer(i) if i128::from(*i) == key => Some(v),
        _ => None,
    })
}

fn cbor_get_text<'a>(map: &'a [(CborValue, CborValue)], key: &str) -> Option<&'a CborValue> {
    map.iter().find_map(|(k, v)| match k {
        CborValue::Text(s) if s == key => Some(v),
        _ => None,
    })
}

pub fn verify_registration(
    payload: &RegisterFinishPayload,
    rp_id: &str,
    expected_origin: &str,
    pending_challenges: &mut HashMap<String, u64>,
) -> Result<StoredPasskey, String> {
    verify_client_data(
        &payload.response.client_data_json,
        "webauthn.create",
        expected_origin,
        pending_challenges,
    )?;

    let att_bytes = decode_b64url(&payload.response.attestation_object)?;
    let att_val: CborValue = ciborium::de::from_reader(att_bytes.as_slice())
        .map_err(|e| format!("attestationObject CBOR invalide: {}", e))?;
    let att_map = att_val
        .as_map()
        .ok_or_else(|| "attestationObject n'est pas une map CBOR".to_string())?;

    let auth_data = cbor_get_text(att_map, "authData")
        .and_then(|v| v.as_bytes())
        .ok_or_else(|| "authData manquant".to_string())?;

    if auth_data.len() < 55 {
        return Err("authData trop court".to_string());
    }

    let expected_rp_hash = Sha256::digest(rp_id.as_bytes());
    if auth_data[0..32] != expected_rp_hash[..] {
        return Err("rpIdHash invalide".to_string());
    }

    let flags = auth_data[32];
    let up = (flags & 0x01) != 0;
    let uv = (flags & 0x04) != 0;
    let at = (flags & 0x40) != 0;
    if !up || !at {
        return Err("Flags WebAuthn UP/AT manquants".to_string());
    }
    if require_user_verification() && !uv {
        return Err("Flag WebAuthn UV (User Verification) manquant".to_string());
    }

    let sign_count = u32::from_be_bytes([auth_data[33], auth_data[34], auth_data[35], auth_data[36]]);
    let cred_len = u16::from_be_bytes([auth_data[53], auth_data[54]]) as usize;
    let cred_end = 55 + cred_len;
    if auth_data.len() <= cred_end {
        return Err("authData tronqué avant la clé publique".to_string());
    }

    let cred_id = &auth_data[55..cred_end];
    let cose_bytes = &auth_data[cred_end..];
    let cose_val: CborValue = ciborium::de::from_reader(cose_bytes)
        .map_err(|e| format!("COSE_Key CBOR invalide: {}", e))?;
    let cose_map = cose_val
        .as_map()
        .ok_or_else(|| "COSE_Key n'est pas une map".to_string())?;

    let kty = cbor_get_int(cose_map, 1)
        .and_then(|v| v.as_integer())
        .map(i128::from);
    let alg = cbor_get_int(cose_map, 3)
        .and_then(|v| v.as_integer())
        .map(i128::from);
    let crv = cbor_get_int(cose_map, -1)
        .and_then(|v| v.as_integer())
        .map(i128::from);

    if kty != Some(2) || alg != Some(-7) || crv != Some(1) {
        return Err("Seul ES256 (P-256) est supporté".to_string());
    }

    let x = cbor_get_int(cose_map, -2)
        .and_then(|v| v.as_bytes())
        .ok_or_else(|| "Coordonnée X manquante".to_string())?;
    let y = cbor_get_int(cose_map, -3)
        .and_then(|v| v.as_bytes())
        .ok_or_else(|| "Coordonnée Y manquante".to_string())?;

    if x.len() != 32 || y.len() != 32 {
        return Err("Coordonnées P-256 invalides".to_string());
    }

    let mut uncompressed = Vec::with_capacity(65);
    uncompressed.push(0x04);
    uncompressed.extend_from_slice(x);
    uncompressed.extend_from_slice(y);
    let point = EncodedPoint::from_bytes(&uncompressed)
        .map_err(|_| "Point P-256 invalide".to_string())?;
    VerifyingKey::from_encoded_point(&point)
        .map_err(|_| "Clé publique P-256 invalide".to_string())?;

    let id_b64 = URL_SAFE_NO_PAD.encode(cred_id);
    if id_b64 != payload.id {
        return Err("Credential ID incohérent".to_string());
    }

    Ok(StoredPasskey {
        id: id_b64,
        x_b64: URL_SAFE_NO_PAD.encode(x),
        y_b64: URL_SAFE_NO_PAD.encode(y),
        sign_count,
        label: payload
            .label
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("iCloud Keychain")
            .to_string(),
        created_at: now_secs(),
    })
}

pub fn verify_assertion(
    payload: &LoginFinishPayload,
    stored: &mut StoredPasskey,
    rp_id: &str,
    expected_origin: &str,
    pending_challenges: &mut HashMap<String, u64>,
) -> Result<(), String> {
    let client_data_hash = verify_client_data(
        &payload.response.client_data_json,
        "webauthn.get",
        expected_origin,
        pending_challenges,
    )?;

    let auth_data = decode_b64url(&payload.response.authenticator_data)?;
    if auth_data.len() < 37 {
        return Err("authenticatorData trop court".to_string());
    }

    let expected_rp_hash = Sha256::digest(rp_id.as_bytes());
    if auth_data[0..32] != expected_rp_hash[..] {
        return Err("rpIdHash invalide".to_string());
    }

    let flags = auth_data[32];
    if (flags & 0x01) == 0 {
        return Err("Flag UP manquant".to_string());
    }
    if require_user_verification() && (flags & 0x04) == 0 {
        return Err("Flag UV (User Verification) manquant".to_string());
    }

    let sign_count = u32::from_be_bytes([auth_data[33], auth_data[34], auth_data[35], auth_data[36]]);
    if sign_count > 0 && stored.sign_count > 0 && sign_count <= stored.sign_count {
        return Err("Compteur de signature invalide (replay?)".to_string());
    }

    let x = decode_b64url(&stored.x_b64)?;
    let y = decode_b64url(&stored.y_b64)?;
    let mut uncompressed = Vec::with_capacity(65);
    uncompressed.push(0x04);
    uncompressed.extend_from_slice(&x);
    uncompressed.extend_from_slice(&y);
    let point = EncodedPoint::from_bytes(&uncompressed)
        .map_err(|_| "Point stocké invalide".to_string())?;
    let verifying_key = VerifyingKey::from_encoded_point(&point)
        .map_err(|_| "Clé publique stockée invalide".to_string())?;

    let sig_bytes = decode_b64url(&payload.response.signature)?;
    let sig = DerSignature::from_bytes(&sig_bytes)
        .map_err(|_| "Signature DER invalide".to_string())?;

    let mut signed_data = Vec::with_capacity(auth_data.len() + client_data_hash.len());
    signed_data.extend_from_slice(&auth_data);
    signed_data.extend_from_slice(&client_data_hash);

    verifying_key
        .verify(&signed_data, &sig)
        .map_err(|_| "Signature Passkey invalide".to_string())?;

    if sign_count > 0 {
        stored.sign_count = sign_count;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn origin_validation_respects_dev_flag() {
        let prod = "https://apiflow.hd.free.fr";
        assert!(is_origin_allowed(prod, prod, false));
        assert!(!is_origin_allowed("http://localhost:3001", prod, false));
        assert!(!is_origin_allowed("http://192.168.1.50:3001", prod, false));
        assert!(is_origin_allowed("http://localhost:3001", prod, true));
        assert!(is_origin_allowed("http://192.168.1.50:3001", prod, true));
        assert!(!is_origin_allowed("https://evil.example", prod, true));
    }
}
