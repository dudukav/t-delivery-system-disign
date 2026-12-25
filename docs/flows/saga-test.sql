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
        PERFORM payment.accept_command(e, 'c1', o, 'capture', 1001, 'RUB');
        RAISE EXCEPTION 'Списание сверх суммы заказа прошло';
    EXCEPTION WHEN SQLSTATE 'P1005' THEN NULL;
    END;
    ASSERT NOT EXISTS (SELECT FROM payment.inbox WHERE consumer = 'payment');
    ASSERT NOT EXISTS (SELECT FROM payment.operations WHERE operation_id = 'c1');
    ASSERT payment.accept_command(e, 'c1', o, 'capture', 1000, 'RUB');
    ASSERT NOT payment.accept_command(e, 'c1', o, 'capture', 1000, 'RUB');
    ASSERT NOT payment.accept_command(gen_random_uuid(), 'c1', o, 'capture', 1000, 'RUB');
    BEGIN
        PERFORM payment.accept_command(e, 'another', o, 'capture', 1000, 'RUB');
        RAISE EXCEPTION 'Подмена операции в повторном событии';
    EXCEPTION WHEN SQLSTATE 'P1009' THEN NULL;
    END;
    BEGIN
        PERFORM payment.accept_command(e, 'c1', o, 'capture', 900, 'RUB');
        RAISE EXCEPTION 'Подмена суммы в повторном событии';
    EXCEPTION WHEN SQLSTATE 'P1004' THEN NULL;
    END;
    ASSERT (SELECT count(*) FROM payment.inbox WHERE consumer = 'payment') = 2;
    ASSERT (SELECT count(*) FROM payment.operations WHERE order_id = o) = 1;
    INSERT INTO payment.webhooks VALUES ('RU', 'bank', 'event1', '{}');
    INSERT INTO payment.webhooks VALUES ('RU', 'bank', 'event1', '{}') ON CONFLICT DO NOTHING;
    ASSERT NOT FOUND;
    INSERT INTO payment.webhooks VALUES ('RU', 'bank2', 'event1', '{}');

    ASSERT NOT payment.reserve('c1', o, 'capture', 1000, 'RUB');
    BEGIN
        PERFORM payment.reserve('c-new', o, 'capture', 1000, 'RUB');
        RAISE EXCEPTION 'Второе списание при неизвестном первом';
    EXCEPTION WHEN SQLSTATE 'P1005' THEN NULL;
    END;
    ASSERT payment.apply_result('c1', o, 'capture', 1000, 'RUB');
    ASSERT NOT payment.apply_result('c1', o, 'capture', 1000, 'RUB');
    BEGIN
        PERFORM payment.apply_result('c1', o, 'capture', 999, 'RUB');
        RAISE EXCEPTION 'Изменённая сумма прошла';
    EXCEPTION WHEN SQLSTATE 'P1004' THEN NULL;
    END;
    BEGIN
        PERFORM payment.reserve('c2', o, 'capture', 1000, 'RUB');
        RAISE EXCEPTION 'Второе списание прошло';
    EXCEPTION WHEN SQLSTATE 'P1005' THEN NULL;
    END;
    ASSERT payment.reserve('r1', o, 'refund', 400, 'RUB');
    ASSERT payment.apply_result('r1', o, 'refund', 400, 'RUB');
    ASSERT NOT payment.apply_result('r1', o, 'refund', 400, 'RUB');
    BEGIN
        INSERT INTO payment.webhooks VALUES ('RU', 'bank', 'event2', '{}');
        PERFORM payment.reserve('r2', o, 'refund', 601, 'RUB');
        RAISE EXCEPTION 'Возврат сверх списанного прошёл';
    EXCEPTION WHEN SQLSTATE 'P1005' THEN NULL;
    END;
    ASSERT NOT EXISTS (SELECT FROM payment.webhooks WHERE provider_event_id = 'event2');
    ASSERT payment.reserve('r3', o, 'refund', 600, 'RUB');
    ASSERT NOT payment.reserve('r3', o, 'refund', 600, 'RUB');
    BEGIN
        PERFORM payment.reserve('r4', o, 'refund', 1, 'RUB');
        RAISE EXCEPTION 'Повторное использование незавершённого возврата';
    EXCEPTION WHEN SQLSTATE 'P1005' THEN NULL;
    END;
    BEGIN
        PERFORM payment.apply_result('r3', o, 'refund', 600, 'KZT');
        RAISE EXCEPTION 'Чужая валюта прошла';
    EXCEPTION WHEN SQLSTATE 'P1004' THEN NULL;
    END;
    ASSERT payment.apply_result('r3', o, 'refund', 600, 'RUB', false);
    ASSERT NOT payment.apply_result('r3', o, 'refund', 600, 'RUB', false);
    BEGIN
        PERFORM payment.apply_result('r3', o, 'refund', 600, 'RUB');
        RAISE EXCEPTION 'Противоречивый исход принят';
    EXCEPTION WHEN SQLSTATE 'P1007' THEN NULL;
    END;
    ASSERT payment.reserve('r5', o, 'refund', 600, 'RUB');
    ASSERT payment.apply_result('r5', o, 'refund', 600, 'RUB');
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
    ASSERT payment.reserve(key, o, 'capture', 900, 'TZS');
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
    ASSERT payment.reserve('TZ:bank:refund',o,'refund',300,'TZS');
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
