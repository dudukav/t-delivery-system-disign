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
    hold_state text NOT NULL DEFAULT 'HELD' CHECK (hold_state IN ('HELD','RELEASED','USED')),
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

-- До разрешения готовить один переход даёт одно сообщение. В PREPARING
-- одной версии соответствуют две последовательные записи stream_seq.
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
        OR (old_status = 'RESTAURANT_PENDING' AND new_status = 'CANCELED')) THEN
        RAISE EXCEPTION 'TRANSITION_CONFLICT' USING ERRCODE = 'P1006';
    END IF;
    UPDATE core.orders SET status = new_status, version = version + 1,
        hold_state = CASE WHEN new_status='CANCELED' THEN 'RELEASED' ELSE hold_state END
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
    review_reason text CHECK (review_reason IN (
        'UNKNOWN_OPERATION','ROUTE_MISMATCH','ORDER_MISMATCH','KIND_MISMATCH',
        'AMOUNT_MISMATCH','CURRENCY_MISMATCH','UNKNOWN_RESULT','CONTRADICTORY_RESULT',
        'ACCOUNT_MISMATCH','PROVIDER_REFERENCE_CONFLICT')),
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
    merchant_account text NOT NULL CHECK (btrim(merchant_account) <> ''),
    market_id text NOT NULL CHECK (market_id ~ '[^[:space:]]'),
    provider text NOT NULL CHECK (provider ~ '[^[:space:]]'),
    order_id uuid NOT NULL REFERENCES payment.balances ON DELETE RESTRICT,
    kind text NOT NULL CHECK (kind IN ('capture','refund')),
    amount_minor bigint NOT NULL CHECK (amount_minor > 0),
    state text NOT NULL DEFAULT 'PENDING' CHECK (state IN ('PENDING','SUCCEEDED','DECLINED'))
);
CREATE INDEX operations_by_order ON payment.operations (order_id);

-- У платежа может быть много уведомлений. Результат банка связываем
-- с одной внутренней операцией, не полагаясь на уникальность номера между счетами.
CREATE TABLE payment.provider_results (
    market_id text NOT NULL,
    provider text NOT NULL,
    merchant_account text NOT NULL,
    provider_operation_id text NOT NULL CHECK (btrim(provider_operation_id) <> ''),
    operation_id text NOT NULL UNIQUE REFERENCES payment.operations,
    PRIMARY KEY (market_id, provider, merchant_account, provider_operation_id)
);

-- Перед вызовом партнёра. До сверки неизвестный результат удерживает резерв.
-- Маршрут фиксируем до вызова банка. Идентификатор операции не разбираем.
CREATE FUNCTION payment.reserve(m text, p text, op text, id uuid, action text,
                                amount bigint, curr text, account text DEFAULT 'pilot')
RETURNS boolean LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO payment.operations (market_id, provider, operation_id, order_id, kind, amount_minor, merchant_account)
    VALUES (m, p, op, id, action, amount, account) ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN
        IF EXISTS (SELECT FROM payment.operations JOIN payment.balances USING (order_id)
                   WHERE operation_id = op AND market_id = m AND provider = p AND merchant_account = account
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
                       AND market_id = m AND provider = p AND merchant_account = account) THEN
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
                                       action text, amount bigint, curr text, account text DEFAULT 'pilot')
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
    RETURN payment.reserve(m, p, op, id, action, amount, curr, account);
END $$;

-- Только для подтверждённого исхода. Тайм-аут не равен отказу.
CREATE FUNCTION payment.apply_result(m text, p text, op text, id uuid, action text,
                                     amount bigint, curr text, success boolean DEFAULT true,
                                     account text DEFAULT 'pilot')
RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    old_state text;
    new_state text := CASE WHEN success THEN 'SUCCEEDED' ELSE 'DECLINED' END;
BEGIN
    SELECT state INTO old_state FROM payment.operations
    WHERE operation_id = op AND market_id = m AND provider = p AND merchant_account = account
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
    amount bigint, curr text, success boolean,
    account text DEFAULT 'pilot', provider_op text DEFAULT NULL
) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE
    body jsonb := jsonb_build_object('operationId', op, 'orderId', id,
        'kind', action, 'amountMinor', amount, 'currency', curr, 'success', success,
        'merchantAccount', account, 'providerOperationId', provider_op);
    expected payment.operations%ROWTYPE;
    reason text;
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
    reason := CASE
        WHEN expected.operation_id IS NULL THEN 'UNKNOWN_OPERATION'
        WHEN (expected.market_id, expected.provider) IS DISTINCT FROM (m, p) THEN 'ROUTE_MISMATCH'
        WHEN expected.merchant_account IS DISTINCT FROM account THEN 'ACCOUNT_MISMATCH'
        WHEN expected.order_id IS DISTINCT FROM id THEN 'ORDER_MISMATCH'
        WHEN expected.kind IS DISTINCT FROM action THEN 'KIND_MISMATCH'
        WHEN expected.amount_minor IS DISTINCT FROM amount THEN 'AMOUNT_MISMATCH'
        WHEN NOT EXISTS (SELECT FROM payment.balances WHERE order_id=id AND currency=curr)
            THEN 'CURRENCY_MISMATCH'
        WHEN success IS NULL THEN 'UNKNOWN_RESULT'
        WHEN expected.state <> 'PENDING' AND (expected.state='SUCCEEDED') <> success
            THEN 'CONTRADICTORY_RESULT'
    END;
    -- Два разных счёта могут получить одинаковую ссылку. У одного счёта
    -- смена ссылки или её повторное использование требуют сверки с выпиской.
    IF reason IS NULL AND provider_op IS NOT NULL THEN
        INSERT INTO payment.provider_results VALUES (m, p, account, provider_op, op)
          ON CONFLICT DO NOTHING;
        IF NOT EXISTS (SELECT FROM payment.provider_results
            WHERE market_id=m AND provider=p AND merchant_account=account
              AND provider_operation_id=provider_op AND operation_id=op) THEN
            reason := 'PROVIDER_REFERENCE_CONFLICT';
        END IF;
    END IF;
    IF reason IS NOT NULL THEN
        UPDATE payment.webhooks SET review_reason = reason
        WHERE market_id = m AND provider = p AND provider_event_id = event_key;
        RETURN false;
    END IF;
    IF NOT payment.apply_result(m, p, op, id, action, amount, curr, success, account) THEN
        RETURN false;
    END IF;
    UPDATE payment.balances SET result_seq = result_seq + 1
        WHERE order_id = id RETURNING result_seq INTO seq;
    INSERT INTO payment.result_outbox(operation_id, stream_id, stream_seq, payload)
        VALUES (op, id, seq, body);
    RETURN true;
END $$;

-- Один заказ, одна авторизация карты. Границы для согласия и для списания
-- могут отличаться. Суммы и сроки берём из подтверждённых записей Core.
CREATE TABLE core.amendments (
    order_id uuid NOT NULL REFERENCES core.orders,
    revision bigint NOT NULL,
    authorized_minor bigint NOT NULL CHECK (authorized_minor > 0),
    confirmed_minor bigint NOT NULL CHECK (confirmed_minor > 0),
    proposed_minor bigint NOT NULL CHECK (proposed_minor > 0
        AND proposed_minor <= least(confirmed_minor,authorized_minor)),
    valid_until timestamptz NOT NULL,
    hold_until timestamptz NOT NULL CHECK (valid_until <= hold_until),
    PRIMARY KEY (order_id, revision)
);

CREATE FUNCTION core.offer_amendment(id uuid, expected bigint, authorized bigint, proposed bigint,
                                    deadline timestamptz, confirmed bigint DEFAULT NULL,
                                    hold_deadline timestamptz DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    prev_amount bigint := coalesce(confirmed,authorized);
    cutoff timestamptz := coalesce(hold_deadline,deadline);
    cancel boolean := proposed > least(authorized,prev_amount);
    rev bigint;
BEGIN
    IF least(authorized,proposed,prev_amount) <= 0 OR authorized IS NULL OR proposed IS NULL
       OR deadline IS NULL THEN
        RAISE EXCEPTION 'INVALID_OFFER' USING ERRCODE='P1006';
    END IF;
    UPDATE core.orders SET version=version+1,
        status=CASE WHEN cancel THEN 'CANCELED' ELSE 'AMENDMENT_PENDING' END,
        hold_state=CASE WHEN cancel THEN 'RELEASED' ELSE hold_state END
      WHERE order_id=id AND version=expected AND status='RESTAURANT_PENDING'
      RETURNING version INTO rev;
    IF NOT FOUND THEN RAISE EXCEPTION 'VERSION_CONFLICT' USING ERRCODE='P1003'; END IF;
    IF cancel THEN
        INSERT INTO core.outbox(stream_id,stream_seq,payload)
          VALUES(id,rev,jsonb_build_object('type','VoidRequested','reason','REQUOTE_REQUIRED',
                                           'status','CANCELED','revision',rev));
        RETURN rev;
    END IF;
    INSERT INTO core.amendments VALUES
        (id,rev,authorized,prev_amount,proposed,least(deadline,cutoff),cutoff);
    INSERT INTO core.outbox(stream_id,stream_seq,payload)
      VALUES(id,rev,jsonb_build_object('type','AmendmentOffered','revision',rev,
                                      'amountMinor',proposed,'validUntil',least(deadline,cutoff)));
    RETURN rev;
END $$;

CREATE TABLE core.capture_waits (
    order_id uuid PRIMARY KEY REFERENCES core.orders,
    operation_id text NOT NULL UNIQUE,
    amount_minor bigint NOT NULL CHECK (amount_minor > 0),
    hold_until timestamptz NOT NULL,
    canceled_by_customer boolean NOT NULL DEFAULT false,
    result text CHECK (result IN ('CAPTURED','DECLINED'))
);

-- Общий переход для принятого рестораном заказа и для согласованной корректировки.
-- При корректировке вход только через resolve_amendment.
CREATE FUNCTION core.start_capture(id uuid, rev bigint, amount bigint, cutoff timestamptz)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    op text := 'capture:' || id || ':' || rev;
    previous text;
    consent_deadline timestamptz;
    expired boolean;
BEGIN
    SELECT status INTO previous FROM core.orders WHERE order_id=id AND version=rev
        AND hold_state='HELD' AND status IN ('RESTAURANT_PENDING','AMENDMENT_PENDING') FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'VERSION_CONFLICT' USING ERRCODE='P1003'; END IF;
    IF previous='AMENDMENT_PENDING' THEN
        SELECT valid_until INTO consent_deadline FROM core.amendments
        WHERE order_id=id AND revision=rev AND proposed_minor=amount AND hold_until=cutoff FOR UPDATE;
        IF NOT FOUND THEN RAISE EXCEPTION 'AMOUNT_CONFLICT' USING ERRCODE='P1004'; END IF;
    END IF;
    expired := clock_timestamp() >= least(cutoff,consent_deadline);
    IF expired THEN
        UPDATE core.orders SET status='CANCELED', hold_state='RELEASED', version=rev+1
            WHERE order_id=id;
        INSERT INTO core.outbox(stream_id,stream_seq,payload)
            VALUES(id,rev+1,jsonb_build_object('type','VoidRequested','revision',rev));
        RETURN 'CANCELED';
    END IF;
    INSERT INTO core.capture_waits(order_id,operation_id,amount_minor,hold_until)
        VALUES(id,op,amount,cutoff);
    UPDATE core.orders SET status='ACCEPTED_AWAITING_CAPTURE', version=rev+1 WHERE order_id=id;
    INSERT INTO core.outbox(stream_id,stream_seq,payload)
        VALUES(id,rev+1,jsonb_build_object('type','CaptureRequested','operationId',op,
                                          'amountMinor',amount,'revision',rev));
    RETURN 'ACCEPTED_AWAITING_CAPTURE';
END $$;

CREATE FUNCTION core.resolve_amendment(id uuid, rev bigint, decision text, agreed_minor bigint DEFAULT NULL)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE proposal core.amendments%ROWTYPE; expired boolean;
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
        RETURN core.start_capture(id,rev,agreed_minor,proposal.hold_until);
    END IF;
    UPDATE core.orders SET status='CANCELED',hold_state='RELEASED',version=rev+1 WHERE order_id=id;
    INSERT INTO core.outbox(stream_id,stream_seq,payload)
        VALUES(id,rev+1,jsonb_build_object('type','VoidRequested','revision',rev));
    RETURN 'CANCELED';
END $$;

-- Локальная отмена допустима, пока клиент ждёт списания. После перехода
-- в PREPARING вызывающий перечитывает версию и запрашивает решение Matching.
CREATE FUNCTION core.cancel_capture(id uuid, expected bigint)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE op text;
BEGIN
    UPDATE core.orders SET status='CANCELED', hold_state='RELEASED', version=version+1
    WHERE order_id=id AND version=expected AND status='ACCEPTED_AWAITING_CAPTURE';
    IF NOT FOUND THEN RAISE EXCEPTION 'VERSION_CONFLICT' USING ERRCODE='P1003'; END IF;

    UPDATE core.capture_waits SET canceled_by_customer=true
    WHERE order_id=id AND result IS NULL RETURNING operation_id INTO STRICT op;
    INSERT INTO core.outbox(stream_id,stream_seq,payload)
        VALUES(id,expected+1,jsonb_build_object('type','CaptureReconciliationRequested',
                'operationId',op,'reason','CUSTOMER_CANCELED','status','CANCELED'));
    RETURN 'CANCELED';
END $$;

-- Таймер и подтверждённый результат Payment блокируют заказ в одном порядке.
-- Таймер не знает исхода списания. Он только закрывает заказ и требует сверки.
CREATE FUNCTION core.finish_capture(id uuid, op text, outcome text, amount bigint DEFAULT NULL)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    current_order core.orders%ROWTYPE;
    pending core.capture_waits%ROWTYPE;
    next_state text;
    event_type text;
    seq bigint;
BEGIN
    IF outcome IS NULL OR outcome NOT IN ('EXPIRE','CAPTURED','DECLINED') THEN
        RAISE EXCEPTION 'INVALID_OUTCOME' USING ERRCODE='P1006';
    END IF;
    SELECT * INTO STRICT current_order FROM core.orders WHERE order_id=id FOR UPDATE;
    SELECT * INTO pending FROM core.capture_waits WHERE order_id=id AND operation_id=op FOR UPDATE;
    IF NOT FOUND OR (outcome<>'EXPIRE' AND amount IS DISTINCT FROM pending.amount_minor) THEN
        RAISE EXCEPTION 'OPERATION_CONFLICT' USING ERRCODE='P1004';
    END IF;
    IF pending.result IS NOT NULL THEN
        IF outcome NOT IN ('EXPIRE',pending.result) THEN
            RAISE EXCEPTION 'CONTRADICTORY_RESULT' USING ERRCODE='P1007';
        END IF;
        RETURN current_order.status;
    END IF;
    IF current_order.status NOT IN ('ACCEPTED_AWAITING_CAPTURE','CANCELED') THEN
        RAISE EXCEPTION 'TRANSITION_CONFLICT' USING ERRCODE='P1006';
    END IF;
    next_state := 'CANCELED';
    IF outcome='EXPIRE' THEN
        IF current_order.status='CANCELED' OR clock_timestamp() < pending.hold_until THEN
            RETURN current_order.status;
        END IF;
        event_type := 'CaptureReconciliationRequested';
    ELSE
        IF outcome='DECLINED' THEN
            event_type := 'VoidRequested';
        ELSIF current_order.status='CANCELED' OR clock_timestamp() >= pending.hold_until THEN
            event_type := 'RefundRequested';
        ELSE
            next_state := 'PREPARING';
            event_type := 'PrepareAllowed';
        END IF;
        UPDATE core.capture_waits SET result=outcome WHERE order_id=id;
    END IF;
    UPDATE core.orders SET status=next_state,version=version+1,
        hold_state=CASE WHEN next_state='PREPARING' THEN 'USED' ELSE 'RELEASED' END
        WHERE order_id=id RETURNING version INTO seq;
    INSERT INTO core.outbox(stream_id,stream_seq,payload)
        VALUES(id,seq,jsonb_build_object('type',event_type,'operationId',op,
                                         'status',next_state,'amountMinor',pending.amount_minor)
          || CASE WHEN event_type='RefundRequested'
                  THEN jsonb_build_object('refundId',
                      (CASE WHEN pending.canceled_by_customer THEN 'canceled:' ELSE 'expired:' END) || op) ELSE '{}'::jsonb END);
    IF next_state='PREPARING' THEN
        INSERT INTO core.outbox(stream_id,stream_seq,payload)
            VALUES(id,seq+1,jsonb_build_object('type','DispatchRequested','orderVersion',seq));
    END IF;
    RETURN next_state;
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
