-- PostgreSQL 16, READ COMMITTED. Схемы моделируют независимые БД.
-- Core проверяет владельца и переходы статусов. Срок котировки проверяют
-- только при создании заказа, чтобы повтор мог вернуть прежний результат.
CREATE SCHEMA core;
CREATE TABLE core.orders (
    order_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    market_id text NOT NULL,
    customer_id text NOT NULL,
    quote_id text NOT NULL,
    request_hash text NOT NULL,
    status text NOT NULL DEFAULT 'PAYMENT_PENDING',
    version bigint NOT NULL DEFAULT 1 CHECK (version > 0),
    UNIQUE (market_id, quote_id)
);
CREATE TABLE core.checkout_keys (
    market_id text NOT NULL,
    customer_id text NOT NULL,
    idempotency_key text NOT NULL,
    order_id uuid NOT NULL REFERENCES core.orders ON DELETE RESTRICT,
    PRIMARY KEY (market_id, customer_id, idempotency_key)
);
CREATE INDEX checkout_by_order ON core.checkout_keys (order_id);

-- В примере один переход даёт одно сообщение. Для нескольких сообщений
-- на один переход нужен отдельный счётчик stream_seq.
CREATE TABLE core.outbox (
    event_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    stream_id uuid NOT NULL REFERENCES core.orders ON DELETE RESTRICT,
    stream_seq bigint NOT NULL CHECK (stream_seq > 0),
    payload jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    published_at timestamptz,
    UNIQUE (stream_id, stream_seq)
);
CREATE INDEX outbox_pending ON core.outbox (created_at, event_id)
    WHERE published_at IS NULL;

-- Хэш канонического запроса не включает ключ повтора. На дубле котировки
-- сохраняем и новый ключ. Конфликт ключа откатывает всю попытку.
CREATE FUNCTION core.checkout(m text, customer text, k text, quote text, body_hash text)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE oid_new uuid;
BEGIN
    INSERT INTO core.orders (market_id, customer_id, quote_id, request_hash)
    VALUES (m, customer, quote, body_hash)
    ON CONFLICT (market_id, quote_id) DO NOTHING RETURNING order_id INTO oid_new;
    IF FOUND THEN
        INSERT INTO core.outbox (stream_id, stream_seq, payload)
        VALUES (oid_new, 1, '{"type":"PaymentStart","status":"PAYMENT_PENDING"}');
    ELSE
        SELECT order_id INTO oid_new FROM core.orders
        WHERE market_id = m AND customer_id = customer
          AND quote_id = quote AND request_hash = body_hash;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'QUOTE_CONFLICT' USING ERRCODE = 'P1001';
        END IF;
    END IF;
    INSERT INTO core.checkout_keys VALUES (m, customer, k, oid_new)
    ON CONFLICT DO NOTHING;
    IF NOT EXISTS (SELECT FROM core.checkout_keys WHERE market_id = m
                   AND customer_id = customer AND idempotency_key = k AND order_id = oid_new) THEN
        RAISE EXCEPTION 'IDEMPOTENCY_CONFLICT' USING ERRCODE = 'P1002';
    END IF;
    RETURN oid_new;
END $$;

CREATE FUNCTION core.advance(id uuid, expected bigint, new_status text,
                             eid uuid DEFAULT gen_random_uuid())
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE seq bigint; old_status text;
BEGIN
    SELECT status INTO old_status FROM core.orders
    WHERE order_id = id AND version = expected FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'VERSION_CONFLICT' USING ERRCODE = 'P1003';
    END IF;
    -- Переходы до решения ресторана. Событие и права проверяет Core.
    IF NOT ((old_status = 'PAYMENT_PENDING' AND new_status IN ('RESTAURANT_PENDING','CANCELED'))
        OR (old_status = 'RESTAURANT_PENDING' AND new_status IN ('ACCEPTED_AWAITING_CAPTURE','CANCELED'))) THEN
        RAISE EXCEPTION 'TRANSITION_CONFLICT' USING ERRCODE = 'P1006';
    END IF;
    UPDATE core.orders SET status = new_status, version = version + 1
    WHERE order_id = id AND version = expected RETURNING version INTO seq;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'VERSION_CONFLICT' USING ERRCODE = 'P1003';
    END IF;
    INSERT INTO core.outbox (event_id, stream_id, stream_seq, payload)
    VALUES (eid, id, seq, jsonb_build_object('status', new_status));
    RETURN seq;
END $$;

-- Payment. Вставка в inbox либо webhooks и обработка сообщения идут
-- в одной локальной транзакции. ACK отправляем только после COMMIT.
CREATE SCHEMA payment;
CREATE TABLE payment.inbox (
    consumer text NOT NULL,
    event_id uuid NOT NULL,
    operation_id text NOT NULL,
    PRIMARY KEY (consumer, event_id)
);
CREATE TABLE payment.webhooks (
    market_id text NOT NULL CHECK (market_id ~ '[^[:space:]]'),
    provider text NOT NULL CHECK (provider ~ '[^[:space:]]'),
    provider_event_id text NOT NULL,
    receipt jsonb NOT NULL,
    review_reason text CHECK (review_reason IN ('UNKNOWN_OPERATION','ROUTE_MISMATCH')),
    PRIMARY KEY (market_id, provider, provider_event_id)
);
CREATE INDEX webhooks_for_review ON payment.webhooks (review_reason)
    WHERE review_reason IS NOT NULL;
CREATE TABLE payment.balances (
    order_id uuid PRIMARY KEY,
    currency text NOT NULL CHECK (currency IN ('RUB','KZT','AED','TZS','LMB')),
    due_minor bigint NOT NULL CHECK (due_minor > 0),
    captured_minor bigint NOT NULL DEFAULT 0 CHECK (captured_minor BETWEEN 0 AND due_minor),
    refunded_minor bigint NOT NULL DEFAULT 0 CHECK (refunded_minor BETWEEN 0 AND captured_minor),
    refund_pending bigint NOT NULL DEFAULT 0 CHECK (refund_pending BETWEEN 0 AND captured_minor - refunded_minor),
    capture_pending boolean NOT NULL DEFAULT false CHECK (NOT capture_pending OR captured_minor = 0)
);
CREATE TABLE payment.operations (
    operation_id text PRIMARY KEY,
    market_id text NOT NULL CHECK (market_id ~ '[^[:space:]]'),
    provider text NOT NULL CHECK (provider ~ '[^[:space:]]'),
    order_id uuid NOT NULL REFERENCES payment.balances ON DELETE RESTRICT,
    kind text NOT NULL CHECK (kind IN ('capture','refund')),
    amount_minor bigint NOT NULL CHECK (amount_minor > 0),
    state text NOT NULL DEFAULT 'PENDING' CHECK (state IN ('PENDING','SUCCEEDED','DECLINED'))
);
CREATE INDEX operations_by_order ON payment.operations (order_id);

-- Перед вызовом партнёра. До сверки неизвестный результат удерживает резерв.
-- Маршрут фиксируем до вызова банка. Идентификатор операции не разбираем.
CREATE FUNCTION payment.reserve(m text, p text, op text, id uuid, action text,
                                amount bigint, curr text)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO payment.operations (market_id, provider, operation_id, order_id, kind, amount_minor)
    VALUES (m, p, op, id, action, amount) ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
        IF EXISTS (SELECT FROM payment.operations JOIN payment.balances USING (order_id)
                   WHERE operation_id = op AND market_id = m AND provider = p
                     AND order_id = id AND kind = action
                     AND amount_minor = amount AND currency = curr) THEN
            RETURN false;
        END IF;
        RAISE EXCEPTION 'OPERATION_CONFLICT' USING ERRCODE = 'P1004';
    END IF;
    -- После ожидания чужого UPDATE PostgreSQL повторно проверяет условие.
    IF action = 'capture' THEN
        UPDATE payment.balances SET capture_pending = true
        WHERE order_id = id AND currency = curr AND captured_minor = 0
          AND NOT capture_pending AND due_minor >= amount;
    ELSE
        -- В этой модели у заказа ровно одно успешное списание.
        IF NOT EXISTS (SELECT FROM payment.operations WHERE order_id = id
                       AND kind = 'capture' AND state = 'SUCCEEDED'
                       AND market_id = m AND provider = p) THEN
            RAISE EXCEPTION 'CAPTURE_ROUTE_CONFLICT' USING ERRCODE = 'P1004';
        END IF;
        UPDATE payment.balances SET refund_pending = refund_pending + amount
        WHERE order_id = id AND currency = curr
          AND captured_minor - refunded_minor - refund_pending >= amount;
    END IF;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'BALANCE_CONFLICT' USING ERRCODE = 'P1005';
    END IF;
    RETURN true;
END $$;

-- Доставка события может повториться. Подтверждать брокеру только после COMMIT.
-- Ключ операции защищает и от того же запроса с новым идентификатором события.
CREATE FUNCTION payment.accept_command(eid uuid, m text, p text, op text, id uuid,
                                       action text, amount bigint, curr text)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO payment.inbox (consumer, event_id, operation_id)
        VALUES ('payment', eid, op) ON CONFLICT DO NOTHING;
    IF NOT FOUND AND NOT EXISTS (
        SELECT FROM payment.inbox
        WHERE consumer = 'payment' AND event_id = eid AND operation_id = op
    ) THEN
        RAISE EXCEPTION 'EVENT_CONFLICT' USING ERRCODE = 'P1009';
    END IF;
    -- Для известной операции reserve сверяет маршрут, сумму, валюту, вид и заказ.
    -- Исключение откатывает в том числе вставку в inbox.
    RETURN payment.reserve(m, p, op, id, action, amount, curr);
END $$;

-- Только для подтверждённого исхода. Тайм-аут не равен отказу.
CREATE FUNCTION payment.apply_result(m text, p text, op text, id uuid, action text,
                                     amount bigint, curr text, success boolean DEFAULT true)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    old_state text;
    new_state text := CASE WHEN success THEN 'SUCCEEDED' ELSE 'DECLINED' END;
BEGIN
    SELECT state INTO old_state FROM payment.operations
    WHERE operation_id = op AND market_id = m AND provider = p
      AND order_id = id AND kind = action
      AND amount_minor = amount FOR UPDATE;
    IF NOT FOUND OR success IS NULL OR NOT EXISTS (
        SELECT FROM payment.balances WHERE order_id = id AND currency = curr
    ) THEN
        RAISE EXCEPTION 'OPERATION_CONFLICT' USING ERRCODE = 'P1004';
    END IF;
    IF old_state = new_state THEN RETURN false; END IF;
    IF old_state <> 'PENDING' THEN
        RAISE EXCEPTION 'CONTRADICTORY_RESULT' USING ERRCODE = 'P1007';
    END IF;
    IF action = 'capture' THEN
        UPDATE payment.balances SET capture_pending = false,
          captured_minor = CASE WHEN success THEN amount ELSE 0 END
        WHERE order_id = id AND currency = curr AND capture_pending;
    ELSE
        UPDATE payment.balances SET refund_pending = refund_pending - amount,
          refunded_minor = refunded_minor + CASE WHEN success THEN amount ELSE 0 END
        WHERE order_id = id AND currency = curr AND refund_pending >= amount;
    END IF;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'BALANCE_CONFLICT' USING ERRCODE = 'P1005';
    END IF;
    UPDATE payment.operations SET state = new_state WHERE operation_id = op;
    RETURN true;
END $$;

-- Локальный результат операции и событие об этом результате неделимы.
-- m и p определяет адаптер по проверенному отправителю уведомления.
ALTER TABLE payment.balances ADD COLUMN result_seq bigint NOT NULL DEFAULT 0;
CREATE TABLE payment.result_outbox (
    event_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    operation_id text NOT NULL UNIQUE REFERENCES payment.operations,
    stream_id uuid NOT NULL REFERENCES payment.balances,
    stream_seq bigint NOT NULL CHECK (stream_seq > 0),
    payload jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    published_at timestamptz,
    UNIQUE (stream_id, stream_seq)
);
CREATE INDEX result_pending ON payment.result_outbox (created_at, event_id)
    WHERE published_at IS NULL;

CREATE FUNCTION payment.receive_result(
    m text, p text, event_key text, op text, id uuid, action text,
    amount bigint, curr text, success boolean
) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    body jsonb := jsonb_build_object('operationId', op, 'orderId', id,
        'kind', action, 'amountMinor', amount, 'currency', curr, 'success', success);
    expected payment.operations%ROWTYPE;
    seq bigint;
BEGIN
    INSERT INTO payment.webhooks (market_id, provider, provider_event_id, receipt)
        VALUES (m, p, event_key, body)
        ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
        IF NOT EXISTS (SELECT FROM payment.webhooks
            WHERE market_id = m AND provider = p AND provider_event_id = event_key
              AND receipt = body) THEN
            RAISE EXCEPTION 'WEBHOOK_CONFLICT' USING ERRCODE = 'P1008';
        END IF;
        RETURN false;
    END IF;
    -- Сохраняем уведомление на разбор даже при неизвестной операции.
    -- Исключение здесь откатило бы запись вместе с причиной.
    SELECT * INTO expected FROM payment.operations WHERE operation_id = op FOR UPDATE;
    IF NOT FOUND OR (expected.market_id, expected.provider) IS DISTINCT FROM (m, p) THEN
        UPDATE payment.webhooks
        SET review_reason = CASE WHEN expected.operation_id IS NULL
                                 THEN 'UNKNOWN_OPERATION' ELSE 'ROUTE_MISMATCH' END
        WHERE market_id = m AND provider = p AND provider_event_id = event_key;
        RETURN false;
    END IF;
    IF NOT payment.apply_result(m, p, op, id, action, amount, curr, success) THEN
        RETURN false;
    END IF;
    UPDATE payment.balances SET result_seq = result_seq + 1
        WHERE order_id = id RETURNING result_seq INTO seq;
    INSERT INTO payment.result_outbox(operation_id, stream_id, stream_seq, payload)
        VALUES (op, id, seq, body);
    RETURN true;
END $$;
-- Частичный заказ с картой. По одному предложению на версию заказа.
-- Зарезервированную сумму и срок берём из подтверждённых записей Core.
CREATE TABLE core.amendments (
    order_id uuid NOT NULL REFERENCES core.orders,
    revision bigint NOT NULL,
    authorized_minor bigint NOT NULL CHECK (authorized_minor > 0),
    proposed_minor bigint NOT NULL CHECK (proposed_minor > 0 AND proposed_minor <= authorized_minor),
    valid_until timestamptz NOT NULL,
    hold_state text NOT NULL DEFAULT 'HELD' CHECK (hold_state IN ('HELD','RELEASED')),
    PRIMARY KEY (order_id, revision)
);

CREATE FUNCTION core.offer_amendment(id uuid, expected bigint, authorized bigint, proposed bigint,
                                    deadline timestamptz) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE rev bigint;
BEGIN
    UPDATE core.orders SET status='AMENDMENT_PENDING', version=version+1
      WHERE order_id=id AND version=expected AND status='RESTAURANT_PENDING'
      RETURNING version INTO rev;
    IF NOT FOUND THEN RAISE EXCEPTION 'VERSION_CONFLICT' USING ERRCODE='P1003'; END IF;
    INSERT INTO core.amendments(order_id,revision,authorized_minor,proposed_minor,valid_until)
      VALUES(id,rev,authorized,proposed,deadline);
    INSERT INTO core.outbox(stream_id,stream_seq,payload)
      VALUES(id,rev,jsonb_build_object('type','AmendmentOffered','revision',rev,
                                      'amountMinor',proposed,'validUntil',deadline));
    RETURN rev;
END $$;

CREATE FUNCTION core.resolve_amendment(id uuid, rev bigint, decision text, agreed_minor bigint DEFAULT NULL)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE proposal core.amendments%ROWTYPE; expired boolean; result text; msg jsonb;
BEGIN
    IF decision IS NULL OR decision NOT IN ('ACCEPT','DECLINE','EXPIRE') THEN
        RAISE EXCEPTION 'INVALID_DECISION' USING ERRCODE='P1006';
    END IF;
    PERFORM 1 FROM core.orders WHERE order_id=id AND version=rev AND status='AMENDMENT_PENDING'
      FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'VERSION_CONFLICT' USING ERRCODE='P1003'; END IF;
    SELECT * INTO STRICT proposal FROM core.amendments WHERE order_id=id AND revision=rev FOR UPDATE;
    -- now() вернул бы время начала транзакции до ожидания блокировки.
    expired := clock_timestamp() >= proposal.valid_until;
    IF decision='EXPIRE' AND NOT expired THEN RETURN 'AMENDMENT_PENDING'; END IF;
    IF decision='ACCEPT' AND NOT expired THEN
        IF agreed_minor IS DISTINCT FROM proposal.proposed_minor THEN
            RAISE EXCEPTION 'AMOUNT_CONFLICT' USING ERRCODE='P1004';
        END IF;
        result := 'ACCEPTED_AWAITING_CAPTURE';
        msg := jsonb_build_object('type','CaptureRequested','amountMinor',agreed_minor);
    ELSE
        result := 'CANCELED';
        UPDATE core.amendments SET hold_state='RELEASED' WHERE order_id=id AND revision=rev;
        msg := jsonb_build_object('type','VoidRequested');
    END IF;
    UPDATE core.orders SET status=result,version=rev+1 WHERE order_id=id;
    INSERT INTO core.outbox(stream_id,stream_seq,payload)
      VALUES(id,rev+1,msg || jsonb_build_object('revision',rev));
    RETURN result;
END $$;

-- Один цикл поиска на заказ. Поколения предложений меняются внутри него.
-- Минимальная модель локального решения Matching до выдачи.
CREATE SCHEMA matching;
CREATE TABLE matching.dispatches (
    order_id uuid PRIMARY KEY,
    state text NOT NULL CHECK (state IN ('SEARCHING','CANCELED','GRANTED','PICKED_UP'))
);
CREATE FUNCTION matching.decide(id uuid, action text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE current_state text; result text;
BEGIN
    IF action IS NULL OR action NOT IN ('START','CANCEL','GRANT','CONFIRM','REVOKE') THEN
        RAISE EXCEPTION 'INVALID_ACTION' USING ERRCODE='P1006';
    END IF;
    IF action IN ('START','CANCEL') THEN
        INSERT INTO matching.dispatches VALUES(id, CASE action WHEN 'CANCEL' THEN 'CANCELED'
                                                               ELSE 'SEARCHING' END)
            ON CONFLICT DO NOTHING;
    END IF;
    SELECT state INTO STRICT current_state FROM matching.dispatches WHERE order_id=id FOR UPDATE;
    -- GRANT уже прошёл проверки готовности и поколения. REVOKE требует сверки с кухней.
    result := CASE
        WHEN current_state='SEARCHING' AND action='CANCEL' THEN 'CANCELED'
        WHEN current_state='SEARCHING' AND action='GRANT' THEN 'GRANTED'
        WHEN current_state='GRANTED' AND action='CONFIRM' THEN 'PICKED_UP'
        WHEN current_state='GRANTED' AND action='REVOKE' THEN 'CANCELED'
        ELSE current_state END;
    IF result <> current_state THEN
        UPDATE matching.dispatches SET state=result WHERE order_id=id;
    END IF;
    RETURN result;
END $$;
