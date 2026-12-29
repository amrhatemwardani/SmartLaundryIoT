-- Migration: IoT Device Backend, Machine Telemetry, and Atomic Sequence Protocol
-- Date: 2026-11-28

-- 1. Create dedicated isolated test machine (Dorm D, out_of_service = 100% isolated from students)
INSERT INTO public.laundry_machines (machine_key, display_name, dorm_class, status)
VALUES ('washer_test_lab', 'Washer 00 (IoT Prototype Lab)', 'D', 'out_of_service')
ON CONFLICT (machine_key) DO NOTHING;

-- 2. Add columns to iot_devices for machine mapping and replay tracking
ALTER TABLE public.iot_devices 
  ADD COLUMN IF NOT EXISTS machine_key text REFERENCES public.laundry_machines(machine_key) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS boot_id text,
  ADD COLUMN IF NOT EXISTS last_seq bigint DEFAULT 0;

-- 3. Update machine_telemetry constraint to allow 'unknown'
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

-- 5. RPC: Authenticate device & fetch metadata
CREATE OR REPLACE FUNCTION public.iot_authenticate_device_v2(
  p_device_key text,
  p_api_key text
)
RETURNS TABLE (
  id uuid,
  device_key text,
  machine_key text,
  dorm_class text,
  active boolean,
  boot_id text,
  last_seq bigint
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
BEGIN
  RETURN QUERY
  SELECT 
    d.id,
    d.device_key,
    d.machine_key,
    d.dorm_class,
    d.active,
    d.boot_id,
    d.last_seq
  FROM public.iot_devices d
  WHERE d.device_key = p_device_key
    AND d.api_key_hash = extensions.digest(p_api_key, 'sha256');
END $$;

GRANT EXECUTE ON FUNCTION public.iot_authenticate_device_v2(text, text) TO service_role, postgres;

-- 6. RPC: Atomic Heartbeat Processing
CREATE OR REPLACE FUNCTION public.iot_process_heartbeat(
  p_device_key text,
  p_api_key text,
  p_boot_id text,
  p_seq bigint,
  p_fw_version text DEFAULT '0.1.0',
  p_uptime_ms bigint DEFAULT NULL,
  p_wifi_rssi integer DEFAULT NULL,
  p_door text DEFAULT NULL,
  p_mpu_ok boolean DEFAULT TRUE
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  d public.iot_devices%ROWTYPE;
BEGIN
  -- Authenticate secret FIRST
  SELECT * INTO d FROM public.iot_devices 
  WHERE device_key = p_device_key 
    AND api_key_hash = extensions.digest(p_api_key, 'sha256');
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'unauthorized', 'status', 401);
  END IF;

  -- Check active
  IF NOT d.active THEN
    RETURN jsonb_build_object('ok', false, 'error', 'device_inactive', 'status', 403);
  END IF;

  -- Check machine assigned
  IF d.machine_key IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'device_unassigned_to_machine', 'status', 403);
  END IF;

  -- Idempotent duplicate check
  IF d.boot_id = p_boot_id AND d.last_seq = p_seq THEN
    RETURN jsonb_build_object('ok', true, 'duplicate', true);
  END IF;

  -- Stale sequence check
  IF d.boot_id = p_boot_id AND d.last_seq IS NOT NULL AND p_seq < d.last_seq THEN
    RETURN jsonb_build_object('ok', false, 'error', 'stale_sequence', 'last_seq', d.last_seq, 'status', 409);
  END IF;

  -- Atomic update
  UPDATE public.iot_devices
  SET last_seq = p_seq,
      boot_id = p_boot_id,
      last_seen_at = now()
  WHERE id = d.id;

  RETURN jsonb_build_object(
    'ok', true,
    'server_time', now(),
    'machine_key', d.machine_key,
    'dorm_class', d.dorm_class
  );
END $$;

GRANT EXECUTE ON FUNCTION public.iot_process_heartbeat(text, text, text, bigint, text, bigint, integer, text, boolean) TO service_role, postgres;

-- 7. RPC: Atomic Device Event Logging
CREATE OR REPLACE FUNCTION public.iot_process_device_event(
  p_device_key text,
  p_api_key text,
  p_boot_id text,
  p_seq bigint,
  p_event_type text,
  p_age_ms integer DEFAULT 0,
  p_details jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  d public.iot_devices%ROWTYPE;
  evt_id bigint;
  event_ts timestamptz;
  sanitized_details jsonb;
BEGIN
  -- Authenticate secret FIRST
  SELECT * INTO d FROM public.iot_devices 
  WHERE device_key = p_device_key 
    AND api_key_hash = extensions.digest(p_api_key, 'sha256');
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'unauthorized', 'status', 401);
  END IF;

  -- Check active
  IF NOT d.active THEN
    RETURN jsonb_build_object('ok', false, 'error', 'device_inactive', 'status', 403);
  END IF;

  -- Check machine assigned
  IF d.machine_key IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'device_unassigned_to_machine', 'status', 403);
  END IF;

  -- Idempotent duplicate check
  IF d.boot_id = p_boot_id AND d.last_seq = p_seq THEN
    RETURN jsonb_build_object('ok', true, 'duplicate', true);
  END IF;

  -- Stale sequence check
  IF d.boot_id = p_boot_id AND d.last_seq IS NOT NULL AND p_seq < d.last_seq THEN
    RETURN jsonb_build_object('ok', false, 'error', 'stale_sequence', 'last_seq', d.last_seq, 'status', 409);
  END IF;

  -- Validate event_type
  IF p_event_type NOT IN ('door_opened', 'door_closed', 'node_boot', 'mpu_fault', 'mpu_recovered', 'wifi_reconnected') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'invalid_event_type', 'status', 400);
  END IF;

  -- Whitelist and limit details size
  sanitized_details := jsonb_build_object(
    'door', p_details->>'door',
    'uptime_ms', p_details->>'uptime_ms',
    'vib_rms_g', p_details->>'vib_rms_g',
    'source', p_details->>'source',
    'error_code', p_details->>'error_code',
    'firmware', p_details->>'firmware'
  );

  event_ts := now() - (coalesce(greatest(0, p_age_ms), 0) || ' milliseconds')::interval;

  -- Single transaction write
  INSERT INTO public.device_events(device_id, event_type, machine_key, details, created_at)
  VALUES (d.id, p_event_type, d.machine_key, sanitized_details, event_ts)
  RETURNING id INTO evt_id;

  UPDATE public.iot_devices
  SET last_seq = p_seq,
      boot_id = p_boot_id,
      last_seen_at = now()
  WHERE id = d.id;

  RETURN jsonb_build_object(
    'ok', true,
    'event_id', evt_id,
    'server_time', now(),
    'machine_key', d.machine_key
  );
END $$;

GRANT EXECUTE ON FUNCTION public.iot_process_device_event(text, text, text, bigint, text, integer, jsonb) TO service_role, postgres;

-- 8. RPC: Atomic Machine State Processing (Throttled Telemetry & Combined Heartbeat)
CREATE OR REPLACE FUNCTION public.iot_process_machine_state(
  p_device_key text,
  p_api_key text,
  p_boot_id text,
  p_seq bigint,
  p_vib_rms_g double precision,
  p_machine_state text,
  p_source text DEFAULT 'esp32',
  p_door text DEFAULT 'closed',
  p_uptime_ms bigint DEFAULT NULL,
  p_wifi_rssi integer DEFAULT NULL,
  p_mpu_ok boolean DEFAULT TRUE
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  d public.iot_devices%ROWTYPE;
  cur_telem public.machine_telemetry%ROWTYPE;
  should_upsert boolean := false;
  details_payload jsonb;
BEGIN
  -- Authenticate secret FIRST
  SELECT * INTO d FROM public.iot_devices 
  WHERE device_key = p_device_key 
    AND api_key_hash = extensions.digest(p_api_key, 'sha256');
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'unauthorized', 'status', 401);
  END IF;

  -- Check active
  IF NOT d.active THEN
    RETURN jsonb_build_object('ok', false, 'error', 'device_inactive', 'status', 403);
  END IF;

  -- Check machine assigned
  IF d.machine_key IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'device_unassigned_to_machine', 'status', 403);
  END IF;

  -- Validate state
  IF p_machine_state NOT IN ('unknown', 'idle', 'running', 'fault') THEN
    RETURN jsonb_build_object('ok', false, 'error', 'invalid_machine_state', 'status', 400);
  END IF;

  -- Idempotent duplicate check
  IF d.boot_id = p_boot_id AND d.last_seq = p_seq THEN
    RETURN jsonb_build_object('ok', true, 'duplicate', true);
  END IF;

  -- Stale sequence check
  IF d.boot_id = p_boot_id AND d.last_seq IS NOT NULL AND p_seq < d.last_seq THEN
    RETURN jsonb_build_object('ok', false, 'error', 'stale_sequence', 'last_seq', d.last_seq, 'status', 409);
  END IF;

  -- Check existing telemetry
  SELECT * INTO cur_telem FROM public.machine_telemetry WHERE machine_key = d.machine_key;

  -- Throttled upsert rule: upsert if state changed, door changed, or >= 60 seconds elapsed
  IF cur_telem.machine_key IS NULL 
     OR cur_telem.state <> p_machine_state 
     OR (cur_telem.details->>'door') IS DISTINCT FROM p_door
     OR now() - cur_telem.reported_at >= interval '60 seconds' THEN
    should_upsert := true;
  END IF;

  details_payload := jsonb_build_object(
    'door', p_door,
    'vib_rms_g', p_vib_rms_g,
    'source', p_source,
    'mpu_ok', p_mpu_ok,
    'wifi_rssi', p_wifi_rssi,
    'uptime_ms', p_uptime_ms
  );

  IF should_upsert THEN
    INSERT INTO public.machine_telemetry(machine_key, device_id, state, details, reported_at)
    VALUES (d.machine_key, d.id, p_machine_state, details_payload, now())
    ON CONFLICT (machine_key) DO UPDATE 
      SET device_id = excluded.device_id,
          state = excluded.state,
          details = excluded.details,
          reported_at = now();
  END IF;

  -- Always update last_seen_at and sequence atomically
  UPDATE public.iot_devices
  SET last_seq = p_seq,
      boot_id = p_boot_id,
      last_seen_at = now()
  WHERE id = d.id;

  RETURN jsonb_build_object(
    'ok', true,
    'machine_key', d.machine_key,
    'state', p_machine_state,
    'telemetry_upserted', should_upsert,
    'reported_at', now()
  );
END $$;

GRANT EXECUTE ON FUNCTION public.iot_process_machine_state(text, text, text, bigint, double precision, text, text, text, bigint, integer, boolean) TO service_role, postgres;

-- 9. RPC: Device Poll (Active Reservation Check, Privacy Safe)
CREATE OR REPLACE FUNCTION public.iot_poll_reservation(
  p_device_key text,
  p_api_key text
)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  d public.iot_devices%ROWTYPE;
  v_ticket_id uuid;
  v_starts_at timestamptz;
  v_ends_at timestamptz;
  v_now timestamptz := now();
  v_window_open boolean := false;
  v_rem_sec integer := 0;
BEGIN
  -- Authenticate secret FIRST
  SELECT * INTO d FROM public.iot_devices 
  WHERE device_key = p_device_key 
    AND api_key_hash = extensions.digest(p_api_key, 'sha256');
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'unauthorized', 'status', 401);
  END IF;

  IF NOT d.active THEN
    RETURN jsonb_build_object('ok', false, 'error', 'device_inactive', 'status', 403);
  END IF;

  IF d.machine_key IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'error', 'device_unassigned_to_machine', 'status', 403);
  END IF;

  -- Find active confirmed booking for this machine around current time
  -- Window: from 10 mins before slot start until slot finish
  SELECT 
    t.id, 
    s.starts_at, 
    s.starts_at + (s.duration_minutes || ' minutes')::interval
  INTO v_ticket_id, v_starts_at, v_ends_at
  FROM public.laundry_tickets t
  JOIN public.laundry_slots s ON s.id = t.slot_id
  WHERE s.machine_key = d.machine_key
    AND t.status = 'confirmed'
    AND v_now >= (s.starts_at - interval '10 minutes')
    AND v_now <= (s.starts_at + (s.duration_minutes || ' minutes')::interval)
  ORDER BY s.starts_at ASC
  LIMIT 1;

  IF v_ticket_id IS NOT NULL THEN
    v_window_open := (v_now >= (v_starts_at - interval '10 minutes') AND v_now <= (v_starts_at + interval '15 minutes'));
    v_rem_sec := greatest(0, extract(epoch from (v_ends_at - v_now))::integer);

    RETURN jsonb_build_object(
      'ok', true,
      'machine_key', d.machine_key,
      'dorm_class', d.dorm_class,
      'has_active_booking', true,
      'booking', jsonb_build_object(
        'ticket_id', v_ticket_id,
        'slot_starts_at', v_starts_at,
        'slot_ends_at', v_ends_at,
        'unlock_window_open', v_window_open,
        'time_remaining_sec', v_rem_sec
      )
    );
  ELSE
    RETURN jsonb_build_object(
      'ok', true,
      'machine_key', d.machine_key,
      'dorm_class', d.dorm_class,
      'has_active_booking', false,
      'booking', NULL
    );
  END IF;
END $$;

GRANT EXECUTE ON FUNCTION public.iot_poll_reservation(text, text) TO service_role, postgres;
