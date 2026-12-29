#!/usr/bin/env python3
import json
import ssl
import sys
import urllib.request
import urllib.error
import uuid

BASE_URL = "https://qggmohpbanqugnmmqwnx.supabase.co/functions/v1"
DEVICE_KEY = "esp32_washer_test_lab"
DEVICE_SECRET = "9b7071560964b77ef0d6e26b6e6228fc21aeb111d0044adee3392268aa1ef87b"

ctx = ssl.create_default_context()

def make_request(endpoint, method="POST", headers=None, body=None):
    url = f"{BASE_URL}/{endpoint}"
    req_headers = {
        "x-device-key": DEVICE_KEY,
        "x-device-secret": DEVICE_SECRET,
        "content-type": "application/json",
    }
    if headers:
        req_headers.update(headers)
    
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    
    try:
        with urllib.request.urlopen(req, context=ctx) as response:
            status = response.status
            resp_body = response.read().decode("utf-8")
            try:
                parsed = json.loads(resp_body)
            except Exception:
                parsed = resp_body
            return status, parsed
    except urllib.error.HTTPError as e:
        status = e.code
        resp_body = e.read().decode("utf-8")
        try:
            parsed = json.loads(resp_body)
        except Exception:
            parsed = resp_body
        return status, parsed

results = []

def record(test_num, name, passed, status, expected_status, details):
    icon = "[PASS]" if passed else "[FAIL]"
    print(f"{icon} Test {test_num:02d}: {name} -> HTTP {status} (Expected {expected_status})")
    results.append({
        "test": test_num,
        "name": name,
        "passed": passed,
        "status": status,
        "expected": expected_status,
        "details": details
    })

def run_tests():
    boot_id = str(uuid.uuid4())
    print(f"Starting API Test Suite with test boot_id: {boot_id}")
    print("=" * 65)

    # 1. Device Poll with Valid Auth
    status, body = make_request("device-poll", method="GET")
    passed = (status == 200 and body.get("ok") is True and body.get("machine_key") == "washer_test_lab")
    record(1, "GET /device-poll (Valid Auth)", passed, status, 200, body)

    # 2. Device Poll with Invalid Secret
    status, body = make_request("device-poll", method="GET", headers={"x-device-secret": "wrong_secret_12345678901234567890123456789012"})
    passed = (status == 401 and body.get("error") == "unauthorized")
    record(2, "GET /device-poll (Invalid Secret -> 401)", passed, status, 401, body)

    # 3. POST /device-heartbeat (Initial seq=1)
    status, body = make_request("device-heartbeat", method="POST", body={
        "boot_id": boot_id,
        "seq": 1,
        "fw_version": "0.1.0",
        "uptime_ms": 10000,
        "wifi_rssi": -65,
        "door": "closed",
        "mpu_ok": True
    })
    passed = (status == 200 and body.get("ok") is True and body.get("machine_key") == "washer_test_lab")
    record(3, "POST /device-heartbeat (Valid seq=1)", passed, status, 200, body)

    # 4. POST /device-heartbeat (Idempotent duplicate seq=1)
    status, body = make_request("device-heartbeat", method="POST", body={
        "boot_id": boot_id,
        "seq": 1,
        "fw_version": "0.1.0"
    })
    passed = (status == 200 and body.get("ok") is True and body.get("duplicate") is True)
    record(4, "POST /device-heartbeat (Duplicate seq=1 -> duplicate=true)", passed, status, 200, body)

    # 5. POST /device-heartbeat (Advance seq to 10)
    status, body = make_request("device-heartbeat", method="POST", body={
        "boot_id": boot_id,
        "seq": 10,
        "fw_version": "0.1.0"
    })
    passed = (status == 200 and body.get("ok") is True)
    record(5, "POST /device-heartbeat (Advance seq to 10)", passed, status, 200, body)

    # 6. POST /device-heartbeat (Stale sequence seq=5 < 10 -> 409 Conflict)
    status, body = make_request("device-heartbeat", method="POST", body={
        "boot_id": boot_id,
        "seq": 5,
        "fw_version": "0.1.0"
    })
    passed = (status == 409 and body.get("error") == "stale_sequence" and body.get("last_seq") == 10)
    record(6, "POST /device-heartbeat (Stale seq=5 < 10 -> 409 Conflict)", passed, status, 409, body)

    # 7. POST /device-heartbeat (Invalid Secret -> 401 Unauthorized)
    status, body = make_request("device-heartbeat", method="POST", headers={"x-device-secret": "wrong_secret_12345678901234567890123456789012"}, body={
        "boot_id": boot_id,
        "seq": 11
    })
    passed = (status == 401 and body.get("error") == "unauthorized")
    record(7, "POST /device-heartbeat (Invalid Secret -> 401)", passed, status, 401, body)

    # 8. POST /machine-state (Valid seq=20, state="unknown")
    status, body = make_request("machine-state", method="POST", body={
        "boot_id": boot_id,
        "seq": 20,
        "vib_rms_g": 0.0038,
        "machine_state": "unknown",
        "source": "esp32",
        "door": "closed",
        "uptime_ms": 25000,
        "wifi_rssi": -62,
        "mpu_ok": True
    })
    passed = (status == 200 and body.get("ok") is True and body.get("state") == "unknown")
    record(8, "POST /machine-state (Valid seq=20, state=unknown)", passed, status, 200, body)

    # 9. POST /machine-state (Duplicate seq=20)
    status, body = make_request("machine-state", method="POST", body={
        "boot_id": boot_id,
        "seq": 20,
        "vib_rms_g": 0.0038,
        "machine_state": "unknown"
    })
    passed = (status == 200 and body.get("ok") is True and body.get("duplicate") is True)
    record(9, "POST /machine-state (Duplicate seq=20 -> duplicate=true)", passed, status, 200, body)

    # 10. POST /machine-state (Stale seq=15 < 20 -> 409 Conflict)
    status, body = make_request("machine-state", method="POST", body={
        "boot_id": boot_id,
        "seq": 15,
        "vib_rms_g": 0.0038,
        "machine_state": "unknown"
    })
    passed = (status == 409 and body.get("error") == "stale_sequence")
    record(10, "POST /machine-state (Stale seq=15 < 20 -> 409 Conflict)", passed, status, 409, body)

    # 11. POST /machine-state (Invalid machine_state -> 400 Bad Request)
    status, body = make_request("machine-state", method="POST", body={
        "boot_id": boot_id,
        "seq": 21,
        "vib_rms_g": 0.0038,
        "machine_state": "spinning_wildly"
    })
    passed = (status == 400 and body.get("error") == "invalid_machine_state")
    record(11, "POST /machine-state (Invalid machine_state -> 400)", passed, status, 400, body)

    # 12. POST /device-event (Valid seq=30, door_opened)
    status, body = make_request("device-event", method="POST", body={
        "boot_id": boot_id,
        "seq": 30,
        "event_type": "door_opened",
        "age_ms": 150,
        "details": {
            "door": "open",
            "vib_rms_g": 0.0040,
            "uptime_ms": 26000
        }
    })
    passed = (status == 200 and body.get("ok") is True and "event_id" in body)
    record(12, "POST /device-event (Valid seq=30, door_opened -> event_id recorded)", passed, status, 200, body)

    # 13. POST /device-event (Duplicate seq=30)
    status, body = make_request("device-event", method="POST", body={
        "boot_id": boot_id,
        "seq": 30,
        "event_type": "door_opened"
    })
    passed = (status == 200 and body.get("ok") is True and body.get("duplicate") is True)
    record(13, "POST /device-event (Duplicate seq=30 -> duplicate=true)", passed, status, 200, body)

    # 14. POST /device-event (Stale seq=25 < 30 -> 409 Conflict)
    status, body = make_request("device-event", method="POST", body={
        "boot_id": boot_id,
        "seq": 25,
        "event_type": "door_closed"
    })
    passed = (status == 409 and body.get("error") == "stale_sequence")
    record(14, "POST /device-event (Stale seq=25 < 30 -> 409 Conflict)", passed, status, 409, body)

    # 15. POST /device-event (Invalid event type -> 400 Bad Request)
    status, body = make_request("device-event", method="POST", body={
        "boot_id": boot_id,
        "seq": 31,
        "event_type": "unknown_bogus_event"
    })
    passed = (status == 400 and body.get("error") == "invalid_event_type")
    record(15, "POST /device-event (Invalid event_type -> 400 Bad Request)", passed, status, 400, body)

    print("=" * 65)
    all_passed = all(r["passed"] for r in results)
    print(f"Test Summary: {sum(1 for r in results if r['passed'])} / {len(results)} PASSED")
    if not all_passed:
        print("Failures detected!")
        sys.exit(1)
    else:
        print("ALL 15 ENDPOINT VERIFICATIONS PASSED 100%!")

if __name__ == "__main__":
    run_tests()
