# Air BLE Simulator (VV-AF-01)

This iOS app emulates the smart air fryer **VV-AF-01** for mobile client development and for **embedded firmware engineers**: the same flows as on real hardware — BLE onboarding, Wi‑Fi, claim, firmware checks, OTA, barcode recipe resolution, cloud commands over MQTT, telemetry.

**Normative contract specification** (source of truth for firmware and apps): the **air-backend** repo, [`docs/bluetooth.md`](../air-backend/docs/bluetooth.md). Below is a condensed summary plus how **this** simulator behaves; if anything disagrees, follow `bluetooth.md` and [`architecture.md`](../air-backend/docs/architecture.md).

---

## 1. BLE: service, characteristics, message format

UUIDs in code are **provisional** (`BleSimulatorConstants.swift` / `BleSimulatorUUIDs`); the embedded team assigns production values — on device, keep the same **semantic** roles.

| UUID | Role |
|------|------|
| `0000AAF0-…` | Air fryer service |
| `0000AAF1-…` | **Challenge** — read + notify: JSON `type: challenge` |
| `0000AAF2-…` | **App → device** — write: JSON (`auth_response`, `key_negotiation`, encrypted `wifi_config`, `claim_token`, `ota_start`) |
| `0000AAF3-…` | **Device → app** — notify: replies (`auth_result`, `wifi_status`, `claim_token_status`, `ota_status`) |
| `0000AAF4-…` | **Manufacturer snapshot** — read: full advertising JSON per spec section 2.2 (on iOS, full Manufacturer Data in the ADV packet is not available to a peripheral, so JSON is exposed only here) |

### 1.1 Advertising and identity

Per spec, in pairing mode advertising carries **Manufacturer Specific Data** (JSON): `device_id`, `model`, `fw_version`, `public_key_id`, `pairing_mode`. The simulator’s ADV packet uses **local name** + service UUID only; the same JSON is available by **reading AAF4**.

### 1.2 Message flow (summary of `type` values)

Aligned with the table in `bluetooth.md` section 13:

- **`challenge`** (device → app, read/notify): `device_id`, `nonce`, `public_key_id`.
- **`auth_response`** (app → device): `signature`, `pairing_session_id` — after cloud `POST …/pairing/verify-challenge`. Real firmware verifies the signature (RS256/ES256). **The simulator does not verify** the signature and immediately sends `auth_result` with `status: ok`.
- **`auth_result`** (device → app): `status` (including `ok`).

Beyond the doc, the simulator and VV Air iOS use a key exchange before Wi‑Fi:

- **`key_negotiation`** (app → device, only after successful auth): `nonce_app` (string), `ephemeral_public` (Base64, **X963** P-256 public key).
- **`key_negotiation_reply`** (device → app): `ephemeral_public` (Base64, device public key).

**Session key derivation** (same as iOS `AirFryerBleSessionCrypto`; firmware must match):

```text
session_key = SHA256( UTF8(nonce_device) || UTF8(nonce_app) || raw_bytes(ECDH_secret) )
```

Wi‑Fi payload encryption: **AES-CTR**, key `session_key` (32 bytes), **16-byte IV per message**, IV and ciphertext as Base64 in the outer JSON.

- **`wifi_config`** (app → device): wrapper  
  `{ "type": "wifi_config", "iv_b64": "<16-byte IV base64>", "ct_b64": "<ciphertext base64>" }`  
  Inner JSON after decrypt: `ssid`, `password`, `country_code` (as `bluetooth.md` section 3). **Plaintext without encryption** is rejected (`wifi_status` with `error_code: encryption_required`).
- **`wifi_status`** (device → app): `state: connected` and fields as in the spec, or `state: error` + `error_code`.
- **`claim_token`** / **`claim_token_status`**: as `bluetooth.md` section 4.

### 1.3 OTA over BLE (simulator / lab only)

In the product spec, **OTA is Wi‑Fi only**, not BLE (`bluetooth.md` sections 2.1 and 8). The simulator additionally accepts on **AAF2**:

```json
{
  "type": "ota_start",
  "target_version": "1.2.3",
  "download_url": "https://…",
  "sha256": "…"
}
```

Notify on **AAF3**: `type: ota_status`, `state: completed` and `fw_version`, or `state: error` (`wifi_required`, `bad_request`, …). Real hardware must download the image over Wi‑Fi and report progress to the cloud (see section 5).

---

## 2. Wi‑Fi: cloud, registration, device tokens

After receiving `claim_token` over BLE, the **device itself** (not the user’s app with an access token) calls the cloud:

- `POST /airfryer/device/register` with header `Authorization: Bearer <device_claim_token>` and body per section 5 of `bluetooth.md` (`device_id`, `model`, `fw_version`, `capabilities`, MACs, etc.).

Then token refresh (`POST /airfryer/device/token/refresh`), TTL policy in `bluetooth.md` section 6 and `architecture.md`.

The device **never** receives a long-lived user access token.

---

## 3. Barcode, SKU, and recipe on device

Normative: **`bluetooth.md` section 9** (QR vs barcode, camera normalization in section 14).

### 3.1 Barcode flow (packaging)

1. The scanner (camera) yields a code string (EAN/UPC-style numeric flow).
2. **Offline:** lookup in firmware **embedded table**. Catalog row format (UTF-8), spec example:  
   `(barcode, sku, recipe_name, temp, sec)` — e.g.  
   `4601234567890,1234567890,"Chicken Wings",180,420`  
   Simulator equivalent: `SimulatorEmbeddedRecipeCatalog.swift` (e.g. code `1` → recipe with no HTTP).
3. **Online (if not in table):**  
   `GET https://<api-host>/airfryer/recipes/by-barcode/{code}`  
   No auth; path is normal URL path encoding. Header `Accept: application/json`.

Response (see section 9.4): minimum for logic — `recipe_name`, `recipe_body.temp`, `recipe_body.time_sec`; may also include `sku` / `SKU`, `version`, `image_url`. Unknown catalog codes may still return **HTTP 200** with mock fields and `version: 1.0-mock` — firmware should distinguish per product policy.

### 3.2 QR

URL + Base64URL payload (v1, CRC32) — full detail in sections 9.2–9.3. Both QR and barcode converge to **one internal recipe JSON** (section 9.5).

### 3.3 SKU in telemetry

The telemetry example in section 7 includes numeric **`SKU`**. After resolving a recipe, firmware should set the actual SKU in publishes for the active cook.

---

## 4. Recipe / cook parameters **from the app** (cloud → device)

Transport: **MQTT subscribe** on the device.

- **Topic:** `airfryer/{device_id}/commands`
- **QoS:** 1  
- **`cook_params_set`** (JSON):

```json
{
  "type": "cook_params_set",
  "cook_name": "Chicken Wings",
  "target_temp_c": 180,
  "target_time_sec": 480
}
```

The simulator applies fields to the UI (name, temperature, duration). On firmware, start or stage your cook state machine.

**`ota_start`** on the same topic (see section 5).

---

## 5. Firmware OTA (Wi‑Fi)

Normative: **`bluetooth.md` section 8**; API detail in `architecture.md`.

1. **Check:** `GET /airfryer/firmware/check?device_id=…&current_version=…` with `Authorization: Bearer <device_token>`, or public `GET /airfryer/firmware/available` (metadata, no token).
2. Download from `download_url`, verify `sha256`, dual-bank / rollback per product policy; **do not** apply OTA during an active cook.
3. **Cloud command (MQTT):** topic `airfryer/{device_id}/commands`, payload:

```json
{
  "type": "ota_start",
  "target_version": "1.2.3"
}
```

4. **OTA status to cloud (MQTT):** the simulator publishes to  
   `airfryer/{device_id}/ota/status`  
   JSON with fields such as `type: ota_status`, `device_id`, `target_version`, `status` (`downloading`, `applying`, `success`, `failed`), `progress` (0–100), optional `message`. The backend may subscribe (see backend `StartMQTTOtaStatusSubscriber`). Replicate on hardware if the cloud expects MQTT progress.

Lab-only **BLE `ota_start`** is in section 1.3 — handy for UI tests without the command broker.

---

## 6. Telemetry (device → cloud)

Normative: **`bluetooth.md` section 7**.

| Parameter | Value |
|-----------|--------|
| Topic | `airfryer/{device_id}/telemetry` |
| QoS | 1 |
| Retained | false |
| Timestamps in payload | UTC, ISO8601 |

Example cook fields: `device_id`, `timestamp`, `state` (`cooking`), `SKU`, `recipe_name`, `temperature_actual`, `temperature_target`, `cooking_start_time`, `planned_end_time`, `wifi_signal_dbm`, `errors`.

**Cadence:** spec says **every 30 s** while cooking; one final message after cook ends; **no** telemetry in idle.

**Simulator:** for lab convenience it sends periodic messages **every 10 s** during a simulated session (`ContentView`), plus on session start/stop. To clear the cloud “snapshot” it also publishes a message with **`state: idle`** (lab behavior; confirm with backend for your environment).

The VV Air client may use **`GET /airfryer/device/status`** (polling) instead of MQTT on the phone.

---

## 7. Build and run

- Open `AirBleSimulator.xcodeproj` in Xcode; build for a **physical iPhone** (CoreBluetooth peripheral mode is limited on the iOS Simulator).
- In the form, set the **HTTP API base** (same as firmware for `firmware/available` and `recipes/by-barcode`) and **MQTT broker** settings (host/port/credentials as in `air-backend/.env`, `MQTT_BROKER_URL`; port often **1883** or **8883** for TLS).

Default constants: `BleSimulatorDefaults` in `BleSimulatorConstants.swift`.

### Factory reset (UI button)

In the **Reset** section, **Factory reset** mimics a user-triggered full device reset for pairing tests.

**What the simulator does** (`AirFryerBlePeripheralController` / `AirFryerSimulatorState`):

- Stops BLE advertising.
- Clears pairing-related state: not authenticated, Wi‑Fi not marked configured, claim token not received, BLE **session key** removed, **last provisioned Wi‑Fi SSID/password** cleared from memory.
- Rotates the **challenge nonce** and starts a fresh pairing window (`beginPairingSession`).
- Rebuilds the GATT table so reads/notifications reflect the new state.

**What is *not* cleared:** `device_id`, `model`, `fw_version`, and `public_key_id` stay as shown in the Device section (same rule as `bluetooth.md` section 10: advertising identity fields do not change after factory reset).

**Firmware reference:** a real factory reset must also wipe cloud credentials on the device (`device_token`, `refresh_token`), clear user binding locally, and return to **Pairing** advertising; see **`bluetooth.md` section 10** for the full list. After reset, the phone must run onboarding again from discovery/challenge.

---

## 8. Hardware porting checklist

- [ ] Same **semantic** GATT roles (even if UUIDs differ): challenge, command write, notify responses, manufacturer snapshot as needed.
- [ ] Challenge → cloud → `auth_response`; verify signature; **ECDH + AES-CTR** for `wifi_config`; reject plaintext once crypto is required.
- [ ] `claim_token` → cloud registration with claim token → device token refresh.
- [ ] Barcode table + `GET …/by-barcode/{code}` + unified internal recipe format; SKU in telemetry.
- [ ] Subscribe to **`airfryer/{device_id}/commands`**: `cook_params_set`, `ota_start`.
- [ ] OTA over Wi‑Fi + publish **`airfryer/{device_id}/ota/status`** (if integrating with the current backend).
- [ ] Publish **`airfryer/{device_id}/telemetry`** per section 7 with the required interval and final message.
- [ ] **Factory reset** clears tokens, Wi‑Fi, pairing/crypto state, and re-enters pairing mode per `bluetooth.md` section 10 (simulator UI documents lab subset above).

When contracts change, update **`air-backend/docs/bluetooth.md`** and align **air-ios** and this repo.
