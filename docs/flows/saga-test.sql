-- Запуск после saga.sql в пустой тестовой базе. Каждый тест откатывает свои изменения.
BEGIN;
SET LOCAL plpgsql.check_asserts = on;
DO $$
DECLARE
    o uuid := core.checkout('RU', 'u1', 'key1', 'q1', 'hash1');
    e uuid := gen_random_uuid();
BEGIN
    ASSERT core.checkout('RU', 'u1', 'key1', 'q1', 'hash1') = o;
    ASSERT core.checkout('RU', 'u1', 'key2', 'q1', 'hash1') = o;
    BEGIN
        PERFORM core.checkout('RU', 'u1', 'key1', 'q1', 'hash2');
        RAISE EXCEPTION 'Изменённый запрос прошёл';
    EXCEPTION WHEN SQLSTATE 'P1001' THEN NULL;
    END;
    BEGIN
        PERFORM core.checkout('RU', 'u1', 'key2', 'q2', 'hash2');
        RAISE EXCEPTION 'Повторный ключ создал заказ';
    EXCEPTION WHEN SQLSTATE 'P1002' THEN NULL;
    END;
    ASSERT (SELECT count(*) FROM core.orders) = 1;
    ASSERT (SELECT count(*) FROM core.outbox) = 1;
    ASSERT (SELECT status = 'PAYMENT_PENDING' AND version = 1 FROM core.orders WHERE order_id = o);
    ASSERT (SELECT payload->>'type' = 'PaymentStart' FROM core.outbox WHERE stream_id = o);
    BEGIN
        PERFORM core.advance(o, 1, 'DELIVERED');
        RAISE EXCEPTION 'Заказ перескочил к вручению';
    EXCEPTION WHEN SQLSTATE 'P1006' THEN NULL;
    END;
    ASSERT core.advance(o, 1, 'RESTAURANT_PENDING', e) = 2;
    BEGIN
        PERFORM core.advance(o, 1, 'CANCELED');
        RAISE EXCEPTION 'Устаревшая версия прошла';
    EXCEPTION WHEN SQLSTATE 'P1003' THEN NULL;
    END;
    BEGIN
        PERFORM core.advance(o, 3, 'CANCELED');
        RAISE EXCEPTION 'Пропуск версии прошёл';
    EXCEPTION WHEN SQLSTATE 'P1003' THEN NULL;
    END;
    BEGIN
        -- Ошибка после UPDATE, но до сохранения нового события.
        PERFORM core.advance(o, 2, 'CANCELED', e);
        RAISE EXCEPTION 'Дубль event_id прошёл';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
    ASSERT (SELECT version = 2 AND status = 'RESTAURANT_PENDING' FROM core.orders WHERE order_id = o);
    BEGIN
        INSERT INTO core.outbox (stream_id, stream_seq, payload) VALUES (o, 2, '{}');
        RAISE EXCEPTION 'Дубль номера в потоке прошёл';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
    ASSERT (SELECT count(*) FROM core.outbox WHERE published_at IS NULL) = 2;
END $$;
ROLLBACK;

BEGIN;
SET LOCAL plpgsql.check_asserts = on;
DO $$
DECLARE
    o uuid := gen_random_uuid();
    e uuid := gen_random_uuid();
BEGIN
    INSERT INTO payment.balances (order_id, currency, due_minor) VALUES (o, 'RUB', 1000);
    INSERT INTO payment.inbox VALUES ('audit', e, 'c1');
    BEGIN
        PERFORM payment.accept_command(e, 'RU', 'bank', 'c1', o, 'capture', 1001, 'RUB');
        RAISE EXCEPTION 'Списание сверх суммы заказа прошло';
    EXCEPTION WHEN SQLSTATE 'P1005' THEN NULL;
    END;
    ASSERT NOT EXISTS (SELECT FROM payment.inbox WHERE consumer = 'payment');
    ASSERT NOT EXISTS (SELECT FROM payment.operations WHERE operation_id = 'c1');
    ASSERT payment.accept_command(e, 'RU', 'bank', 'c1', o, 'capture', 1000, 'RUB');
    ASSERT NOT payment.accept_command(e, 'RU', 'bank', 'c1', o, 'capture', 1000, 'RUB');
    ASSERT NOT payment.accept_command(gen_random_uuid(), 'RU', 'bank', 'c1', o, 'capture', 1000, 'RUB');
    BEGIN
        PERFORM payment.accept_command(e, 'RU', 'bank', 'another', o, 'capture', 1000, 'RUB');
        RAISE EXCEPTION 'Подмена операции в повторном событии';
    EXCEPTION WHEN SQLSTATE 'P1009' THEN NULL;
    END;
    BEGIN
        PERFORM payment.accept_command(e, 'RU', 'bank', 'c1', o, 'capture', 900, 'RUB');
        RAISE EXCEPTION 'Подмена суммы в повторном событии';
    EXCEPTION WHEN SQLSTATE 'P1004' THEN NULL;
    END;
    ASSERT (SELECT count(*) FROM payment.inbox WHERE consumer = 'payment') = 2;
    ASSERT (SELECT count(*) FROM payment.operations WHERE order_id = o) = 1;
    INSERT INTO payment.webhooks VALUES ('RU', 'bank', 'event1', '{}');
    INSERT INTO payment.webhooks VALUES ('RU', 'bank', 'event1', '{}') ON CONFLICT DO NOTHING;
    ASSERT NOT FOUND;
    INSERT INTO payment.webhooks VALUES ('RU', 'bank2', 'event1', '{}');

    ASSERT NOT payment.reserve('RU', 'bank', 'c1', o, 'capture', 1000, 'RUB');
    BEGIN
        PERFORM payment.reserve('RU', 'bank', 'c-new', o, 'capture', 1000, 'RUB');
        RAISE EXCEPTION 'Второе списание при неизвестном первом';
    EXCEPTION WHEN SQLSTATE 'P1005' THEN NULL;
    END;
    ASSERT payment.apply_result('RU', 'bank', 'c1', o, 'capture', 1000, 'RUB');
    ASSERT NOT payment.apply_result('RU', 'bank', 'c1', o, 'capture', 1000, 'RUB');
    BEGIN
        PERFORM payment.apply_result('RU', 'bank', 'c1', o, 'capture', 999, 'RUB');
        RAISE EXCEPTION 'Изменённая сумма прошла';
    EXCEPTION WHEN SQLSTATE 'P1004' THEN NULL;
    END;
    BEGIN
        PERFORM payment.reserve('RU', 'bank', 'c2', o, 'capture', 1000, 'RUB');
        RAISE EXCEPTION 'Второе списание прошло';
    EXCEPTION WHEN SQLSTATE 'P1005' THEN NULL;
    END;
    ASSERT payment.reserve('RU', 'bank', 'r1', o, 'refund', 400, 'RUB');
    ASSERT payment.apply_result('RU', 'bank', 'r1', o, 'refund', 400, 'RUB');
    ASSERT NOT payment.apply_result('RU', 'bank', 'r1', o, 'refund', 400, 'RUB');
    BEGIN
        INSERT INTO payment.webhooks VALUES ('RU', 'bank', 'event2', '{}');
        PERFORM payment.reserve('RU', 'bank', 'r2', o, 'refund', 601, 'RUB');
        RAISE EXCEPTION 'Возврат сверх списанного прошёл';
    EXCEPTION WHEN SQLSTATE 'P1005' THEN NULL;
    END;
    ASSERT NOT EXISTS (SELECT FROM payment.webhooks WHERE provider_event_id = 'event2');
    ASSERT payment.reserve('RU', 'bank', 'r3', o, 'refund', 600, 'RUB');
    ASSERT NOT payment.reserve('RU', 'bank', 'r3', o, 'refund', 600, 'RUB');
    BEGIN
        PERFORM payment.reserve('RU', 'bank', 'r4', o, 'refund', 1, 'RUB');
        RAISE EXCEPTION 'Повторное использование незавершённого возврата';
    EXCEPTION WHEN SQLSTATE 'P1005' THEN NULL;
    END;
    BEGIN
        PERFORM payment.apply_result('RU', 'bank', 'r3', o, 'refund', 600, 'KZT');
        RAISE EXCEPTION 'Чужая валюта прошла';
    EXCEPTION WHEN SQLSTATE 'P1004' THEN NULL;
    END;
    ASSERT payment.apply_result('RU', 'bank', 'r3', o, 'refund', 600, 'RUB', false);
    ASSERT NOT payment.apply_result('RU', 'bank', 'r3', o, 'refund', 600, 'RUB', false);
    BEGIN
        PERFORM payment.apply_result('RU', 'bank', 'r3', o, 'refund', 600, 'RUB');
        RAISE EXCEPTION 'Противоречивый исход принят';
    EXCEPTION WHEN SQLSTATE 'P1007' THEN NULL;
    END;
    ASSERT payment.reserve('RU', 'bank', 'r5', o, 'refund', 600, 'RUB');
    ASSERT payment.apply_result('RU', 'bank', 'r5', o, 'refund', 600, 'RUB');
    ASSERT (SELECT refund_pending = 0 AND NOT capture_pending FROM payment.balances WHERE order_id = o);
    ASSERT (SELECT count(*) FROM payment.operations) = 4;
    ASSERT (SELECT captured_minor = 1000 AND refunded_minor = 1000
            FROM payment.balances WHERE order_id = o);
END $$;
ROLLBACK;

BEGIN;
SET LOCAL plpgsql.check_asserts = on;
DO $$
DECLARE
    o uuid := gen_random_uuid();
    key text := 'TZ:bank:charge';
BEGIN
    INSERT INTO payment.balances (order_id, currency, due_minor) VALUES (o, 'TZS', 900);
    ASSERT payment.reserve('TZ', 'bank', key, o, 'capture', 900, 'TZS');
    -- Падение до COMMIT. Получатель не должен подтверждать webhook.
    BEGIN
        PERFORM payment.receive_result('TZ','bank','n1',key,o,'capture',900,'TZS',true);
        RAISE EXCEPTION 'Прерывание до COMMIT' USING ERRCODE = 'P1010';
    EXCEPTION WHEN SQLSTATE 'P1010' THEN NULL;
    END;
    ASSERT NOT EXISTS (SELECT FROM payment.webhooks WHERE provider_event_id='n1');
    ASSERT NOT EXISTS (SELECT FROM payment.result_outbox WHERE stream_id=o);
    ASSERT (SELECT captured_minor=0 AND capture_pending AND result_seq=0
            FROM payment.balances WHERE order_id=o);
    ASSERT payment.receive_result('TZ','bank','n1',key,o,'capture',900,'TZS',true);
    ASSERT NOT payment.receive_result('TZ','bank','n1',key,o,'capture',900,'TZS',true);
    ASSERT NOT payment.receive_result('TZ','bank','n2',key,o,'capture',900,'TZS',true);
    BEGIN
        PERFORM payment.receive_result('TZ','bank','n1',key,o,'capture',900,'TZS',false);
        RAISE EXCEPTION 'Повтор с изменённым результатом принят';
    EXCEPTION WHEN SQLSTATE 'P1008' THEN NULL;
    END;
    ASSERT payment.reserve('TZ', 'bank', 'TZ:bank:refund',o,'refund',300,'TZS');
    ASSERT payment.receive_result('TZ','bank','n3','TZ:bank:refund',o,'refund',300,'TZS',true);
    ASSERT (SELECT array_agg(stream_seq ORDER BY stream_seq)=ARRAY[1,2]::bigint[]
            FROM payment.result_outbox WHERE stream_id=o);
    ASSERT (SELECT captured_minor=900 AND refunded_minor=300 AND result_seq=2
            FROM payment.balances WHERE order_id=o);
END $$;
ROLLBACK;

BEGIN;
SET LOCAL plpgsql.check_asserts = on;
DO $$
DECLARE
    o uuid := core.checkout('RU','user','partial','partial','hash');
    v bigint := core.advance(o,1,'RESTAURANT_PENDING');
    deadline timestamptz := clock_timestamp() + interval '2 minutes';
BEGIN
    BEGIN
        PERFORM core.offer_amendment(o,v,85000,95000,deadline);
        RAISE EXCEPTION 'Превышена сумма авторизации';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    ASSERT core.offer_amendment(o,v,85000,75000,deadline)=3;
    ASSERT core.resolve_amendment(o,3,'EXPIRE')='AMENDMENT_PENDING';
    BEGIN
        PERFORM core.resolve_amendment(o,3,'ACCEPT',85000);
        RAISE EXCEPTION 'Подмена суммы';
    EXCEPTION WHEN SQLSTATE 'P1004' THEN NULL;
    END;
    ASSERT core.resolve_amendment(o,3,'ACCEPT',75000)='ACCEPTED_AWAITING_CAPTURE';
    ASSERT (SELECT payload->>'type'='CaptureRequested' AND payload->>'amountMinor'='75000'
            FROM core.outbox WHERE stream_id=o AND stream_seq=4);
    o := core.checkout('RU','user','expired','expired','hash');
    v := core.advance(o,1,'RESTAURANT_PENDING');
    ASSERT core.offer_amendment(o,v,85000,75000,clock_timestamp())=3;
    ASSERT core.resolve_amendment(o,3,'ACCEPT',75000)='CANCELED';
    ASSERT (SELECT hold_state='RELEASED' FROM core.amendments WHERE order_id=o);
    ASSERT (SELECT payload->>'type'='VoidRequested' FROM core.outbox WHERE stream_id=o AND stream_seq=4);
    ASSERT NOT EXISTS(SELECT FROM core.outbox WHERE stream_id=o AND payload->>'type'='CaptureRequested');
END $$;
ROLLBACK;

BEGIN;
SET LOCAL plpgsql.check_asserts = on;
DO $$
DECLARE o uuid := gen_random_uuid();
BEGIN
    ASSERT matching.decide(o,'CANCEL')='CANCELED';
    ASSERT matching.decide(o,'START')='CANCELED';
    ASSERT matching.decide(o,'GRANT')='CANCELED';
    o := gen_random_uuid();
    ASSERT matching.decide(o,'START')='SEARCHING';
    ASSERT matching.decide(o,'GRANT')='GRANTED';
    ASSERT matching.decide(o,'CANCEL')='GRANTED';
    ASSERT matching.decide(o,'CONFIRM')='PICKED_UP';
    ASSERT matching.decide(o,'CANCEL')='PICKED_UP';
    o := gen_random_uuid();
    ASSERT matching.decide(o,'START')='SEARCHING';
    ASSERT matching.decide(o,'GRANT')='GRANTED';
    ASSERT matching.decide(o,'REVOKE')='CANCELED';
    ASSERT matching.decide(o,'START')='CANCELED';
END $$;
ROLLBACK;

-- Подпись подтверждает отправителя. Только банк, выбранный для операции,
-- может изменить остаток, в том числе при совпадении номера события.
BEGIN;
SET LOCAL plpgsql.check_asserts = on;
DO $$
DECLARE
    o uuid := gen_random_uuid();
    e uuid := gen_random_uuid();
BEGIN
    INSERT INTO payment.balances (order_id, currency, due_minor) VALUES (o, 'RUB', 5000);
    ASSERT payment.accept_command(e,'RU','bank-A','pay',o,'capture',5000,'RUB');
    BEGIN
        PERFORM payment.accept_command(e,'RU','bank-B','pay',o,'capture',5000,'RUB');
        RAISE EXCEPTION 'Повтор сменил банк операции';
    EXCEPTION WHEN SQLSTATE 'P1004' THEN NULL;
    END;
    BEGIN
        PERFORM payment.apply_result('KZ','bank-A','pay',o,'capture',5000,'RUB');
        RAISE EXCEPTION 'Применён результат другого рынка';
    EXCEPTION WHEN SQLSTATE 'P1004' THEN NULL;
    END;
    ASSERT NOT payment.receive_result('RU','bank-B','n1','pay',o,'capture',5000,'RUB',true);
    ASSERT NOT payment.receive_result('RU','bank-B','n1','pay',o,'capture',5000,'RUB',true);
    ASSERT (SELECT count(*) FROM payment.webhooks WHERE review_reason='ROUTE_MISMATCH'
            AND market_id='RU' AND provider='bank-B' AND receipt->>'operationId'='pay') = 1;
    ASSERT (SELECT state='PENDING' FROM payment.operations WHERE operation_id='pay');
    ASSERT (SELECT captured_minor=0 AND capture_pending FROM payment.balances WHERE order_id=o);
    ASSERT NOT EXISTS (SELECT FROM payment.result_outbox);
    ASSERT NOT payment.receive_result('KZ','bank-A','n1','pay',o,'capture',5000,'RUB',false);
    ASSERT NOT payment.receive_result('RU','bank-A','n0','unknown',o,'capture',5000,'RUB',true);
    ASSERT (SELECT count(*) FROM payment.webhooks WHERE review_reason='ROUTE_MISMATCH') = 2;
    ASSERT (SELECT count(*) FROM payment.webhooks WHERE review_reason='UNKNOWN_OPERATION') = 1;
    ASSERT (SELECT state='PENDING' AND market_id='RU' AND provider='bank-A'
            FROM payment.operations WHERE operation_id='pay');
    ASSERT (SELECT captured_minor=0 AND capture_pending AND result_seq=0
            FROM payment.balances WHERE order_id=o);
    ASSERT NOT EXISTS (SELECT FROM payment.result_outbox);
    ASSERT payment.receive_result('RU','bank-A','n1','pay',o,'capture',5000,'RUB',true);
    ASSERT NOT payment.receive_result('RU','bank-A','n1','pay',o,'capture',5000,'RUB',true);
    ASSERT (SELECT count(*) FROM payment.result_outbox WHERE stream_id=o) = 1;

    BEGIN
        PERFORM payment.reserve('RU','bank-B','refund',o,'refund',500,'RUB');
        RAISE EXCEPTION 'Возврат через другой банк';
    EXCEPTION WHEN SQLSTATE 'P1004' THEN NULL;
    END;
    ASSERT payment.reserve('RU','bank-A','refund',o,'refund',500,'RUB');
    ASSERT NOT payment.receive_result('RU','bank-B','n2','refund',o,'refund',500,'RUB',true);
    ASSERT (SELECT review_reason='ROUTE_MISMATCH' FROM payment.webhooks
            WHERE market_id='RU' AND provider='bank-B' AND provider_event_id='n2');
    ASSERT (SELECT state='PENDING' FROM payment.operations WHERE operation_id='refund');
    ASSERT (SELECT captured_minor=5000 AND refunded_minor=0 AND refund_pending=500 AND result_seq=1
            FROM payment.balances WHERE order_id=o);
    ASSERT NOT EXISTS (SELECT FROM payment.result_outbox WHERE operation_id='refund');
    ASSERT payment.receive_result('RU','bank-A','n2','refund',o,'refund',500,'RUB',true);
    ASSERT (SELECT refunded_minor=500 AND refund_pending=0 AND result_seq=2
            FROM payment.balances WHERE order_id=o);
END $$;
ROLLBACK;

-- Один логический интервал на ступень. Здесь проверяем результаты вызовов,
-- пропускную способность HTTP измеряют отдельно на стенде.
BEGIN;
SET LOCAL plpgsql.check_asserts = on;
DO $$
DECLARE
    n integer;
    k integer;
    buyer text;
    oid_seen uuid;
    ids uuid[];
    replies integer;
BEGIN
    FOREACH n IN ARRAY ARRAY[91,181,301] LOOP
        buyer := 'load-' || n;
        ids := ARRAY[]::uuid[];
        replies := 0;
        FOR i IN 1..(n + 149) LOOP
            k := (i - 1) % n + 1;
            oid_seen := core.checkout('RU', buyer, 'key-' || k, buyer || '-' || k, 'body-' || k);
            ASSERT oid_seen IS NOT NULL;
            replies := replies + 1;
            IF i <= n THEN
                ids[k] := oid_seen;
            ELSE
                ASSERT ids[k] = oid_seen;
            END IF;
        END LOOP;
        ASSERT replies = CASE n WHEN 91 THEN 240 WHEN 181 THEN 330 WHEN 301 THEN 450 END;
        ASSERT (SELECT count(DISTINCT id) FROM unnest(ids) AS t(id)) = n;
        ASSERT (SELECT count(*) FROM core.orders WHERE customer_id=buyer) = n;
        ASSERT (SELECT count(*) FROM core.checkout_keys WHERE customer_id=buyer) = n;
        ASSERT NOT EXISTS (
            SELECT o.order_id FROM core.orders o
            LEFT JOIN core.outbox b ON b.stream_id=o.order_id AND b.payload->>'type'='PaymentStart'
            WHERE o.customer_id=buyer GROUP BY o.order_id HAVING count(b.event_id) <> 1
        );
    END LOOP;
END $$;
ROLLBACK;
