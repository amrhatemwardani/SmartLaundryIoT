# Smart Laundry IoT Node — Device-Facing API Contract (v1.2)

**Target Prototype Machine:** `washer_test_lab` ("Washer 00 · IoT Prototype Lab", Dorm C)  
**Hardware Node:** ESP32 DevKit V1 (30-pin) + Magnetic Door Reed Switch (GPIO 27) + MPU6050 Accelerometer (I2C 21/22)  
**Backend:** Supabase Edge Functions (Deno / HTTPS)  
**Base URL:** `https://qggmohpbanqugnmmqwnx.supabase.co/functions/v1`

---

## 1. Step 0 Inspection Baseline & Database Evidence

### 1.1. Row Level Security (RLS) Status
Verified directly against `pg_tables` and `pg_policies`:
* `iot_devices`: **ENABLED** (`rowsecurity = true`), **0 public policies** (Default Deny; only `service_role` backend access).
* `device_events`: **ENABLED** (`rowsecurity = true`), **0 public policies** (Default Deny; only `service_role` backend access).
* `access_credentials`: **ENABLED** (`rowsecurity = true`), **0 public policies** (Default Deny; only `service_role` backend access).
* `door_events`: **ENABLED** (`rowsecurity = true`), policy: `door_events_admin_read` (SELECT only for admin & assigned dorm supervisor).
* `machine_telemetry`: **ENABLED** (`rowsecurity = true`), policy: `machine_telemetry_staff_read` (SELECT only for staff & approved dorm students).

### 1.2. Primary Keys & Constraints
* `machine_telemetry`: Primary Key is `(machine_key)` (text).
  * **Upsert Compatibility:** Confirmed. Upsert statements target `ON CONFLICT (machine_key) DO UPDATE SET ...`.
* `device_events`: Primary Key is `(id)` (bigint auto-increment). Append-only transition log.
* Existing CHECK Constraints (`pg_constraint`):
  * `machine_telemetry_state_check`: `CHECK ((state = ANY (ARRAY['idle'::text, 'running'::text, 'fault'::text, 'offline'::text])))`
  * `laundry_machines_status_check`: `CHECK ((status = ANY (ARRAY['available'::text, 'out_of_service'::text, 'offline'::text])))`
  * `laundry_tickets_status_check`: `CHECK ((status = ANY (ARRAY['pending_payment'::text, 'confirmed'::text, 'completed'::text, 'cancelled'::text, 'no_show'::text, 'failed'::text, 'expired'::text])))`
  * `door_events_outcome_check`: `CHECK ((outcome = ANY (ARRAY['granted'::text, 'denied'::text])))`
  * `laundry_machines_dorm_class_check`: `CHECK ((dorm_class = ANY (ARRAY['A'::text, 'B'::text, 'C'::text, 'D'::text])))` (No FK, CHECK only).

### 1.3. Realtime Publication
* Currently only `notifications` is registered in `supabase_realtime`. `machine_telemetry` will be added idempotently.

---

## 2. Test Machine Isolation Proof (Evidence-Based)

To prove that student bookings cannot touch the test prototype machine:

1. **Why `washer_c02` was disqualified:**
   * Querying `laundry_slots WHERE machine_key = 'washer_c02'` revealed **192 active calendar slots** between `2026-11-23` and `2026-11-30`. Students in Dorm C can see and reserve these slots on the website.
2. **Dedicated Machine Specification:**
   * Key: **`washer_test_lab`**
   * Display Name: `"Washer 00 (IoT Prototype Lab)"`
   * Dorm Class: **`'D'`**
   * Status: **`'out_of_service'`**
3. **Isolation Proof Points:**
   * **RLS Visibility:** The RLS policy `laundry_machines_room_read` evaluates `p.dorm_class = laundry_machines.dorm_class`. In the database, **zero students have `dorm_class = 'D'`** (`SELECT COUNT(*) FROM student_profiles WHERE dorm_class = 'D'` returns `0`). Therefore, the RLS policy evaluates to `false` for every student.
   * **Calendar Slot Isolation:** Zero slots are generated for `washer_test_lab`. Even if slots were generated, `laundry_slots_room_read` joins on `dorm_class`, completely hiding all slots from students.
   * **Booking Logic Isolation:** In `student_get_slot_machines(starts_at)`, the RPC explicitly filters `WHERE lm.dorm_class = p.dorm_class`. Since no student is in Dorm D, it is never queried. Furthermore, `status = 'out_of_service'` sets `avail := false` unconditionally.

---

## 3. Security, Authentication & JWT Architecture

### 3.1. JWT Verification Disabled on Device Endpoints
* Supabase Edge Functions enforce user JWT verification by default.
* For the device endpoints (`device-heartbeat`, `device-event`, `machine-state`, `device-poll`), **`verify_jwt = false`** is explicitly configured in `supabase/config.toml` (and CLI `--no-verify-jwt`).
* The ESP32 does **NOT** send, receive, or refresh user JWT tokens, nor does it require an anon key.
* Authentication is handled **exclusively** by custom server-side validation of:
  ```http
  X-Device-Key: <device_key>
  X-Device-Secret: <64_character_hex_secret>
  ```

### 3.2. Authentication & Timing-Attack Hardening
1. The Edge Function receives `X-Device-Key` and `X-Device-Secret`.
2. The server computes the SHA-256 hash of `X-Device-Secret`.
3. The server compares the hash against `iot_devices.api_key_hash`.
4. If the key does not exist OR the secret hash does not match: return **`401 Unauthorized`**.
5. Only **AFTER** the secret is verified, the server checks:
   * If `active = false`: return **`403 Forbidden`** with `{"error": "device_inactive"}`.
   * If `machine_key IS NULL`: return **`403 Forbidden`** with `{"error": "device_unassigned_to_machine"}`.
   *(Checking the secret before the status prevents enumeration of registered devices).*

### 3.3. Server-Side Offline Detection
* Offline status is computed strictly on the server from `iot_devices.last_seen_at`.
* **Offline Timeout: 45 seconds**.
  * `is_online = (last_seen_at IS NOT NULL AND now() - last_seen_at <= interval '45 seconds')`.
* The server and website never trust the device to self-report "I am online".

---

## 4. Sequence Tracking, Idempotency & Transactional Atomicity

### 4.1. Sequence Protocol
* **`boot_id`**: Random UUID generated by the ESP32 on each hardware reboot (`esp_random()`).
* **`seq`**: 64-bit integer counter starting at `1` on boot and incrementing by `1` with each transmission.

### 4.2. Atomic Transaction Execution
The sequence check and data write are executed in **ONE single database transaction** inside a PostgreSQL function (`iot_record_device_event` and `iot_record_machine_state`):
1. **Idempotent Duplicate (`boot_id == device.boot_id AND seq == device.last_seq`):**
   * Server returns **`200 OK`** with `{"ok": true, "duplicate": true}`.
   * **Zero side effects** (no duplicate event log, no state change).
2. **Stale / Replay (`boot_id == device.boot_id AND seq < device.last_seq`):**
   * Server returns **`409 Conflict`** with `{"error": "stale_sequence", "last_seq": N}`.
3. **Valid New Sequence (`boot_id != device.boot_id OR seq > device.last_seq`):**
   * Both the sequence update (`last_seq = seq, boot_id = boot_id, last_seen_at = now()`) and the data write (`device_events` or `machine_telemetry`) happen in the same atomic transaction.
   * If the data write fails, the entire transaction rolls back so `seq` is never consumed without persisting the data.

---

## 5. Firmware Operational Rules

The ESP32 firmware author must adhere to these rules:

1. **Single In-Flight Request:** The ESP32 must have at most **one HTTP request in flight** at any time. Wait for a response or timeout (5000 ms) before initiating another call.
2. **Sequence Assignment at Send Time:** `seq` is assigned immediately before transmitting the packet.
3. **Retry Identity:** If an HTTP request fails due to Wi-Fi dropout or timeout, the retry **must reuse the exact same `seq` and request body**.
4. **409 Conflict Handling:** If the server returns `409 Conflict`, the device reads `last_seq`, sets its local sequence counter to `last_seq + 1`, and discards the stale request.
5. **Offline Event Queue (FIFO):**
   * When Wi-Fi is down, the ESP32 buffers at most **5 transition events** in RAM.
   * If the queue is full and a new event occurs, the **oldest event is dropped** (FIFO buffer).
   * Buffered events include `age_ms` (elapsed milliseconds between event occurrence and transmission).
6. **Top-Level `age_ms`:** `age_ms` is a top-level JSON field in `POST /device-event`, **not** inside `details`.

---

## 6. Endpoints Specification

### 6.1. `POST /device-heartbeat`
* **Purpose:** Lightweight periodic ping when the machine is idle.
* **Frequency:** Every **30 seconds** (when no `machine-state` is being sent).
* **Payload Size:** < 300 bytes.

#### Request Body:
```json
{
  "boot_id": "c71a396e-52db-43e9-a4b3-d2d854e7d120",
  "seq": 101,
  "fw_version": "0.1.0",
  "uptime_ms": 3600000,
  "wifi_rssi": -65,
  "door": "closed",
  "mpu_ok": true
}
```

#### Response (`200 OK`):
```json
{
  "ok": true,
  "server_time": "2026-11-28T01:25:00.000Z",
  "machine_key": "washer_test_lab",
  "dorm_class": "D"
}
```

#### Duplicate Retry Response (`200 OK`):
```json
{
  "ok": true,
  "duplicate": true
}
```

---

### 6.2. `POST /device-event`
* **Purpose:** Real-time state transition logging (door opened, door closed, reboot, sensor fault).
* **Frequency:** **Immediate on transition**.
* **Payload Size:** Max 1 KB.

#### Request Body:
```json
{
  "boot_id": "c71a396e-52db-43e9-a4b3-d2d854e7d120",
  "seq": 102,
  "event_type": "door_opened",
  "age_ms": 250,
  "details": {
    "door": "open",
    "vib_rms_g": 0.0042,
    "uptime_ms": 3601200
  }
}
```

#### Allowed `event_type` values:
`"door_opened"`, `"door_closed"`, `"node_boot"`, `"mpu_fault"`, `"mpu_recovered"`, `"wifi_reconnected"`.

#### Details Hardening Rules:
* `details` must be a valid JSON object of **at most 1 KB (1024 bytes)**.
* Whitelisted keys: `door`, `uptime_ms`, `vib_rms_g`, `source`, `error_code`, `firmware`.
* Note: `age_ms` is a **top-level field**, not inside `details`.
* Server calculates: `created_at = now() - (age_ms * interval '1 millisecond')`.

#### Retention Suggestion:
`device_events` is an audit/transition log. Recommend a retention prune:
`DELETE FROM public.device_events WHERE created_at < now() - interval '30 days'`.

---

### 6.3. `POST /machine-state` (Combined State & Heartbeat)
* **Purpose:** Reports washing machine vibration RMS and operational state.
* **Storage Rules (No event spam):**
  * Does **NOT** insert into `device_events`.
  * Stores all metrics (`door`, `vib_rms_g`, `source`, `mpu_ok`, `wifi_rssi`, `uptime_ms`) in `machine_telemetry.details`.
  * **Throttled Upsert:** Upserts `machine_telemetry` **only when state or door changes, or at most every 60 seconds**.
  * On unchanged intermediate pings, the server updates only `iot_devices.last_seen_at` and `last_seq`.

#### Request Body:
```json
{
  "boot_id": "c71a396e-52db-43e9-a4b3-d2d854e7d120",
  "seq": 103,
  "vib_rms_g": 0.0041,
  "machine_state": "unknown",
  "source": "esp32",
  "door": "closed",
  "uptime_ms": 3610000,
  "wifi_rssi": -64,
  "mpu_ok": true
}
```

#### Allowed `machine_state` values:
`"unknown"` (uncalibrated prototype), `"idle"`, `"running"`, `"fault"`.

#### Response (`200 OK`):
```json
{
  "ok": true,
  "machine_key": "washer_test_lab",
  "state": "unknown",
  "telemetry_upserted": true,
  "reported_at": "2026-11-28T01:25:10.000Z"
}
```

---

### 6.4. `GET /device-poll` (No PII / Privacy Safe)
* **Purpose:** Queries whether an authorized student reservation is active for this machine.
* **Privacy Hardening:** Contains **NO student personal data** (no names, emails, or IDs sent to the physical device).
* **Frequency:** Polled every **20–30 seconds** or upon door interaction.

#### Request Headers:
```http
X-Device-Key: esp32_washer_test_lab
X-Device-Secret: <your_64_hex_secret>
```

#### Response with Active Booking (`200 OK`):
```json
{
  "machine_key": "washer_test_lab",
  "dorm_class": "D",
  "has_active_booking": true,
  "booking": {
    "ticket_id": "31d934cd-ce62-4bd5-9792-88bef32f64eb",
    "slot_starts_at": "2026-11-28T01:30:00.000Z",
    "slot_ends_at": "2026-11-28T02:00:00.000Z",
    "unlock_window_open": true,
    "time_remaining_sec": 1200
  }
}
```

#### Response with No Booking (`200 OK`):
```json
{
  "machine_key": "washer_test_lab",
  "dorm_class": "D",
  "has_active_booking": false,
  "booking": null
}
```

---

## 7. TLS Architecture & Self-Signed Root Certificates

### 7.1. Live Server Chain Analysis
Running `openssl s_client -connect qggmohpbanqugnmmqwnx.supabase.co:443 -showcerts -servername qggmohpbanqugnmmqwnx.supabase.co` confirms:
1. `depth=0 CN=supabase.co` (Issued by: `Google Trust Services WE1`)
2. `depth=1 CN=WE1` (Issued by: `GTS Root R4`)
3. `depth=2 CN=GTS Root R4` (Cross-signed by: `GlobalSign Root CA`, expires **2028-01-28 00:00:42 GMT**)
4. **Live Root Anchor:** The connection completes validation at **GlobalSign Root CA**. Because Supabase is hosted behind Google Cloud/Cloudflare edge CDN, the endpoint may present a direct GTS Root chain or cross-signed GlobalSign chain depending on region and rotation.

Below are the two verified **self-signed Root CAs** (`subject == issuer`).

---

### 7.2. Certificate 1: Self-Signed Google Trust Services Root R4 (`GTS Root R4`)
* **Source:** Official Google PKI repository (`https://pki.goog/roots.pem`)
* **Verification Command Output:**
  ```text
  $ openssl x509 -in gts_root_r4_self_signed.pem -noout -subject -issuer -dates -fingerprint -sha256
  subject=C=US, O=Google Trust Services LLC, CN=GTS Root R4
  issuer=C=US, O=Google Trust Services LLC, CN=GTS Root R4
  notBefore=Jun 22 00:00:00 2016 GMT
  notAfter=Jun 22 00:00:00 2036 GMT
  sha256 Fingerprint=34:9D:FA:40:58:C5:E2:63:12:3B:39:8A:E7:95:57:3C:4E:13:13:C8:3F:E6:8F:93:55:6C:D5:E8:03:1B:3C:7D
  ```

#### PEM:
```text
-----BEGIN CERTIFICATE-----
MIICCTCCAY6gAwIBAgINAgPlwGjvYxqccpBQUjAKBggqhkjOPQQDAzBHMQswCQYD
VQQGEwJVUzEiMCAGA1UEChMZR29vZ2xlIFRydXN0IFNlcnZpY2VzIExMQzEUMBIG
A1UEAxMLR1RTIFJvb3QgUjQwHhcNMTYwNjIyMDAwMDAwWhcNMzYwNjIyMDAwMDAw
WjBHMQswCQYDVQQGEwJVUzEiMCAGA1UEChMZR29vZ2xlIFRydXN0IFNlcnZpY2Vz
IExMQzEUMBIGA1UEAxMLR1RTIFJvb3QgUjQwdjAQBgcqhkjOPQIBBgUrgQQAIgNi
AATzdHOnaItgrkO4NcWBMHtLSZ37wWHO5t5GvWvVYRg1rkDdc/eJkTBa6zzuhXyi
QHY7qca4R9gq55KRanPpsXI5nymfopjTX15YhmUPoYRlBtHci8nHc8iMai/lxKvR
HYqjQjBAMA4GA1UdDwEB/wQEAwIBhjAPBgNVHRMBAf8EBTADAQH/MB0GA1UdDgQW
BBSATNbrdP9JNqPV2Py1PsVq8JQdjDAKBggqhkjOPQQDAwNpADBmAjEA6ED/g94D
9J+uHXqnLrmvT/aDHQ4thQEd0dlq7A/Cr8deVl5c1RxYIigL9zC2L7F8AjEA8GE8
p/SgguMh1YQdc4acLa/KNJvxn7kjNuK8YAOdgLOaVsjh4rsUecrNIdSUtUlD
-----END CERTIFICATE-----
```

---

### 7.3. Certificate 2: Self-Signed GlobalSign Root CA (`Root-R1`)
* **Source:** Official GlobalSign repository (`https://secure.globalsign.com/cacert/Root-R1.crt`)
* **Verification Command Output:**
  ```text
  $ openssl x509 -in globalsign_root_r1_self_signed.pem -noout -subject -issuer -dates -fingerprint -sha256
  subject=C=BE, O=GlobalSign nv-sa, OU=Root CA, CN=GlobalSign Root CA
  issuer=C=BE, O=GlobalSign nv-sa, OU=Root CA, CN=GlobalSign Root CA
  notBefore=Sep  1 12:00:00 1998 GMT
  notAfter=Jan 28 12:00:00 2028 GMT
  sha256 Fingerprint=EB:D4:10:40:E4:BB:3E:C7:42:C9:E3:81:D3:1E:F2:A4:1A:48:B6:68:5C:96:E7:CE:F3:C1:DF:6C:D4:33:1C:99
  ```
⚠️ *Note: GlobalSign Root CA R1 expires on **2028-01-28 12:00:00 GMT**.*

#### PEM:
```text
-----BEGIN CERTIFICATE-----
MIIDdTCCAl2gAwIBAgILBAAAAAABFUtaw5QwDQYJKoZIhvcNAQEFBQAwVzELMAkG
A1UEBhMCQkUxGTAXBgNVBAoTEEdsb2JhbFNpZ24gbnYtc2ExEDAOBgNVBAsTB1Jv
b3QgQ0ExGzAZBgNVBAMTEkdsb2JhbFNpZ24gUm9vdCBDQTAeFw05ODA5MDExMjAw
MDBaFw0yODAxMjgxMjAwMDBaMFcxCzAJBgNVBAYTAkJFMRkwFwYDVQQKExBHbG9i
YWxTaWduIG52LXNhMRAwDgYDVQQLEwdSb290IENBMRswGQYDVQQDExJHbG9iYWxT
aWduIFJvb3QgQ0EwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEKAoIBAQDaDuaZ
jc6j40+Kfvvxi4Mla+pIH/EqsLmVEQS98GPR4mdmzxzdzxtIK+6NiY6arymAZavp
xy0Sy6scTHAHoT0KMM0VjU/43dSMUBUc71DuxC73/OlS8pF94G3VNTCOXkNz8kHp
1Wrjsok6Vjk4bwY8iGlbKk3Fp1S4bInMm/k8yuX9ifUSPJJ4ltbcdG6TRGHRjcdG
snUOhugZitVtbNV4FpWi6cgKOOvyJBNPc1STE4U6G7weNLWLBYy5d4ux2x8gkasJ
U26Qzns3dLlwR5EiUWMWea6xrkEmCMgZK9FGqkjWZCrXgzT/LCrBbBlDSgeF59N8
9iFo7+ryUp9/k5DPAgMBAAGjQjBAMA4GA1UdDwEB/wQEAwIBBjAPBgNVHRMBAf8E
BTADAQH/MB0GA1UdDgQWBBRge2YaRQ2XyolQL30EzTSo//z9SzANBgkqhkiG9w0B
AQUFAAOCAQEA1nPnfE920I2/7LqivjTFKDK1fPxsnCwrvQmeU79rXqoRSLblCKOz
yj1hTdNGCbM+w6DjY1Ub8rrvrTnhQ7k4o+YviiY776BQVvnGCv04zcQLcFGUl5gE
38NflNUVyRRBnMRddWQVDf9VMOyGj/8N7yy5Y0b2qvzfvGn9LhJIZJrglfCm7ymP
AbEVtQwdpf5pLGkkeB6zpxxxYu7KyJesF12KwvhHhm4qxFYxldBniYUr+WymXUad
DKqC5JlR3XC321Y9YeRq4VzW9v493kHMB65jUr9TU/Qr6cf9tveCX4XSQRjbgbME
HMUfpIBvFSDJ3gyICh3WZlXi/EjJKSZp4A==
-----END CERTIFICATE-----
```

---

## 8. Proposed Additive Migration (PROPOSAL ONLY — NOT APPLIED)

```sql
-- Migration: Additive IoT Device Mapping & State Constraint Update
-- Real constraint name from pg_constraint: machine_telemetry_state_check

-- 1. Create dedicated test machine (Dorm D, out_of_service = zero student booking conflicts)
INSERT INTO public.laundry_machines (machine_key, display_name, dorm_class, status)
VALUES ('washer_test_lab', 'Washer 00 (IoT Prototype Lab)', 'D', 'out_of_service')
ON CONFLICT (machine_key) DO NOTHING;

-- 2. Add columns to iot_devices
ALTER TABLE public.iot_devices 
  ADD COLUMN IF NOT EXISTS machine_key text REFERENCES public.laundry_machines(machine_key) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS boot_id text,
  ADD COLUMN IF NOT EXISTS last_seq bigint DEFAULT 0;

-- 3. Safely update machine_telemetry constraint to allow 'unknown'
ALTER TABLE public.machine_telemetry 
  DROP CONSTRAINT IF EXISTS machine_telemetry_state_check;

ALTER TABLE public.machine_telemetry 
  ADD CONSTRAINT machine_telemetry_state_check 
  CHECK (state IN ('unknown', 'idle', 'running', 'fault', 'offline'));

-- 4. Idempotently add machine_telemetry to supabase_realtime publication
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_publication_tables 
    WHERE pubname = 'supabase_realtime' AND tablename = 'machine_telemetry'
  ) THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.machine_telemetry;
  END IF;
END $$;
```
