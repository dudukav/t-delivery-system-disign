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
    market_id text NOT NULL,
    provider text NOT NULL,
    provider_event_id text NOT NULL,
    receipt jsonb NOT NULL,
    PRIMARY KEY (market_id, provider, provider_event_id)
);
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
    order_id uuid NOT NULL REFERENCES payment.balances ON DELETE RESTRICT,
    kind text NOT NULL CHECK (kind IN ('capture','refund')),
    amount_minor bigint NOT NULL CHECK (amount_minor > 0),
    state text NOT NULL DEFAULT 'PENDING' CHECK (state IN ('PENDING','SUCCEEDED','DECLINED'))
);
CREATE INDEX operations_by_order ON payment.operations (order_id);

-- Перед вызовом партнёра. До сверки неизвестный результат удерживает резерв.
-- Ключ op включает область провайдера и основание операции.
CREATE FUNCTION payment.reserve(op text, id uuid, action text, amount bigint, curr text)
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO payment.operations (operation_id, order_id, kind, amount_minor)
    VALUES (op, id, action, amount) ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
        IF EXISTS (SELECT FROM payment.operations JOIN payment.balances USING (order_id)
                   WHERE operation_id = op AND order_id = id AND kind = action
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
CREATE FUNCTION payment.accept_command(eid uuid, op text, id uuid, action text,
                                       amount bigint, curr text)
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
    -- Для известной операции reserve сверяет сумму, валюту, вид и заказ.
    -- Исключение откатывает в том числе вставку в inbox.
    RETURN payment.reserve(op, id, action, amount, curr);
END $$;

-- Только для подтверждённого исхода. Тайм-аут не равен отказу.
CREATE FUNCTION payment.apply_result(op text, id uuid, action text, amount bigint,
                                     curr text, success boolean DEFAULT true)
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    old_state text;
    new_state text := CASE WHEN success THEN 'SUCCEEDED' ELSE 'DECLINED' END;
BEGIN
    SELECT state INTO old_state FROM payment.operations
    WHERE operation_id = op AND order_id = id AND kind = action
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
-- Адаптер до вызова проверяет подпись, маршрут, владельца и допустимость финального статуса.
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
    seq bigint;
BEGIN
    INSERT INTO payment.webhooks VALUES (m, p, event_key, body)
        ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
        IF NOT EXISTS (SELECT FROM payment.webhooks
            WHERE market_id = m AND provider = p AND provider_event_id = event_key
              AND receipt = body) THEN
            RAISE EXCEPTION 'WEBHOOK_CONFLICT' USING ERRCODE = 'P1008';
        END IF;
        RETURN false;
    END IF;
    IF NOT payment.apply_result(op, id, action, amount, curr, success) THEN
        RETURN false;
    END IF;
    UPDATE payment.balances SET result_seq = result_seq + 1
        WHERE order_id = id RETURNING result_seq INTO seq;
    INSERT INTO payment.result_outbox(operation_id, stream_id, stream_seq, payload)
        VALUES (op, id, seq, body);
    RETURN true;
END $$;
