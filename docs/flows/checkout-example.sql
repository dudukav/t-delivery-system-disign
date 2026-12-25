-- Запустить после saga.sql в отдельной учебной БД
-- Один ресторан, одна карта, два блюда и заранее проверенная акция из примера
BEGIN;
SET LOCAL plpgsql.check_asserts = on;
SET LOCAL statement_timeout = '10s';

CREATE TABLE core.demo_menu (
    restaurant_id text PRIMARY KEY,
    menu_version bigint NOT NULL,
    accepting boolean NOT NULL
);
CREATE TABLE core.demo_items (
    restaurant_id text REFERENCES core.demo_menu,
    item_id text,
    price_minor bigint NOT NULL CHECK (price_minor > 0),
    available boolean NOT NULL,
    PRIMARY KEY (restaurant_id, item_id)
);
CREATE TABLE core.demo_quotes (
    quote_id text PRIMARY KEY,
    customer_id text NOT NULL,
    restaurant_id text NOT NULL REFERENCES core.demo_menu,
    menu_version bigint NOT NULL,
    expires_at timestamptz NOT NULL,
    amount_minor bigint NOT NULL CHECK (amount_minor > 0)
);
CREATE TABLE core.demo_holds (
    order_id uuid PRIMARY KEY REFERENCES core.orders,
    points integer NOT NULL CHECK (points > 0)
);

INSERT INTO core.demo_menu VALUES ('r7', 42, true);
INSERT INTO core.demo_items VALUES ('r7','a',70000,true), ('r7','b',50000,true);
INSERT INTO core.demo_quotes VALUES ('q17','u1','r7',42,clock_timestamp()+interval '2 minutes',115000);

-- Обёртка дополняет минимальный пример из saga.sql проверкой цены и стоп-листа
CREATE FUNCTION core.demo_buy(customer text, key_text text, quote text, fingerprint text)
RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE
    q core.demo_quotes%ROWTYPE;
    menu core.demo_menu%ROWTYPE;
    oid uuid;
    total bigint;
BEGIN
    SELECT * INTO STRICT q FROM core.demo_quotes
        WHERE quote_id=quote AND customer_id=customer FOR UPDATE;

    -- Повтор после закрытия меню возвращает уже созданный заказ
    IF EXISTS (SELECT FROM core.orders WHERE market_id='RU' AND quote_id=quote) THEN
        RETURN core.checkout('RU',customer,key_text,quote,fingerprint);
    END IF;

    SELECT * INTO STRICT menu FROM core.demo_menu
        WHERE restaurant_id=q.restaurant_id FOR SHARE;
    IF NOT menu.accepting OR menu.menu_version <> q.menu_version THEN
        RAISE EXCEPTION 'MENU_CHANGED' USING ERRCODE='P1010';
    END IF;
    IF clock_timestamp() >= q.expires_at THEN
        RAISE EXCEPTION 'QUOTE_EXPIRED' USING ERRCODE='P1011';
    END IF;

    -- Блокировку меню берут и все редакторы блюд, включая изменение стоп-листа
    SELECT sum(price_minor) INTO total FROM core.demo_items
        WHERE restaurant_id=q.restaurant_id AND item_id IN ('a','b') AND available
        HAVING count(*)=2;
    IF total IS NULL OR total < 100000 OR total + 10000 - 10000 - 5000 <> q.amount_minor THEN
        RAISE EXCEPTION 'PRICE_OR_STOCK_CHANGED' USING ERRCODE='P1012';
    END IF;

    oid := core.checkout('RU',customer,key_text,quote,fingerprint);
    INSERT INTO core.demo_holds VALUES (oid,50);
    RETURN oid;
END $$;

DO $$
DECLARE
    oid uuid;
    key_op text;
    command_id uuid;
BEGIN
    -- Тот же номер меню в расчёте и БД. Проверяем доступность самой позиции
    UPDATE core.demo_items SET available=false WHERE restaurant_id='r7' AND item_id='b';
    BEGIN
        PERFORM core.demo_buy('u1','buy-1','q17','body1');
        RAISE EXCEPTION 'Создан заказ с блюдом из стоп-листа';
    EXCEPTION WHEN SQLSTATE 'P1012' THEN NULL;
    END;
    UPDATE core.demo_items SET available=true WHERE restaurant_id='r7' AND item_id='b';

    UPDATE core.demo_quotes SET expires_at=clock_timestamp() WHERE quote_id='q17';
    BEGIN
        PERFORM core.demo_buy('u1','buy-1','q17','body1');
        RAISE EXCEPTION 'Заказ по просроченному расчёту';
    EXCEPTION WHEN SQLSTATE 'P1011' THEN NULL;
    END;
    UPDATE core.demo_quotes SET expires_at=clock_timestamp()+interval '2 minutes';

    -- Сначала воспроизводим конфликт цены между расчётом и оформлением
    UPDATE core.demo_menu SET menu_version=43;
    UPDATE core.demo_items SET price_minor=51000 WHERE item_id='b';
    BEGIN
        PERFORM core.demo_buy('u1','buy-1','q17','body1');
        RAISE EXCEPTION 'Создан заказ по старой цене';
    EXCEPTION WHEN SQLSTATE 'P1010' THEN NULL;
    END;
    ASSERT NOT EXISTS (SELECT FROM core.orders WHERE quote_id='q17');
    ASSERT NOT EXISTS (SELECT FROM core.demo_holds);

    INSERT INTO core.demo_quotes VALUES ('q18','u1','r7',43,clock_timestamp()+interval '2 minutes',116000);
    -- После нового расчёта ресторан успел убрать вторую позицию
    UPDATE core.demo_items SET available=false WHERE item_id='b';
    UPDATE core.demo_menu SET menu_version=44;
    BEGIN
        PERFORM core.demo_buy('u1','buy-2','q18','body2');
        RAISE EXCEPTION 'Покупка позиции после изменения меню';
    EXCEPTION WHEN SQLSTATE 'P1010' THEN NULL;
    END;
    ASSERT NOT EXISTS (SELECT FROM core.checkout_keys WHERE idempotency_key='buy-2');
    UPDATE core.demo_items SET available=true WHERE item_id='b';
    -- Возвращаем цену пиццы и супа. Оформляем по новому расчёту
    UPDATE core.demo_menu SET menu_version=45;
    UPDATE core.demo_items SET price_minor=50000 WHERE item_id='b';
    INSERT INTO core.demo_quotes VALUES ('q19','u1','r7',45,clock_timestamp()+interval '2 minutes',115000);
    oid := core.demo_buy('u1','buy-3','q19','body3');
    UPDATE core.demo_menu SET accepting=false;
    UPDATE core.demo_quotes SET expires_at=clock_timestamp() WHERE quote_id='q19';
    ASSERT core.demo_buy('u1','buy-3','q19','body3')=oid;
    BEGIN
        PERFORM core.demo_buy('u1','buy-3','q19','different');
        RAISE EXCEPTION 'Изменённое тело с прежним ключом';
    EXCEPTION WHEN SQLSTATE 'P1001' THEN NULL;
    END;
    ASSERT (SELECT count(*)=1 FROM core.demo_holds WHERE order_id=oid);
    ASSERT (SELECT count(*)=1 FROM core.outbox WHERE stream_id=oid);
    RAISE NOTICE 'OK. Старая цена отклонена, при повторе один заказ и один резерв';

    -- В реальной системе шаги ниже идут через очередь после фиксации Core
    PERFORM core.advance(oid,1,'RESTAURANT_PENDING');
    ASSERT core.start_capture(oid,2,115000,clock_timestamp()+interval '2 minutes')
        ='ACCEPTED_AWAITING_CAPTURE';
    SELECT event_id, payload->>'operationId' INTO STRICT command_id, key_op
    FROM core.outbox WHERE stream_id=oid AND payload->>'type'='CaptureRequested';
    INSERT INTO payment.balances(order_id,currency,due_minor) VALUES (oid,'RUB',115000);
    ASSERT payment.accept_command(command_id,'RU','bank',key_op,oid,'capture',115000,'RUB');
    ASSERT NOT payment.accept_command(command_id,'RU','bank',key_op,oid,'capture',115000,'RUB');
    -- Чужой банк получает подтверждение приёма только после записи причины разбора
    ASSERT NOT payment.receive_result('RU','other-bank','evt-1',key_op,oid,'capture',115000,'RUB',true);
    ASSERT (SELECT review_reason='ROUTE_MISMATCH' FROM payment.webhooks
            WHERE provider='other-bank' AND provider_event_id='evt-1');
    ASSERT (SELECT state='PENDING' FROM payment.operations WHERE operation_id=key_op);
    ASSERT NOT EXISTS (SELECT FROM payment.result_outbox WHERE stream_id=oid);
    ASSERT payment.receive_result('RU','bank','evt-1',key_op,oid,'capture',115000,'RUB',true,'pilot','bank-718');
    ASSERT NOT payment.receive_result('RU','bank','evt-2',key_op,oid,'capture',115000,'RUB',true,'pilot','bank-718');
    ASSERT (SELECT count(*)=1 FROM payment.provider_results
            WHERE market_id='RU' AND provider='bank' AND merchant_account='pilot'
              AND provider_operation_id='bank-718' AND operation_id=key_op);
    -- Сверка суммы при повторе с изменённым содержимым
    BEGIN
        PERFORM payment.receive_result('RU','bank','evt-1',key_op,oid,'capture',114999,'RUB',true,'pilot','bank-718');
        RAISE EXCEPTION 'Банк подменил сумму';
    EXCEPTION WHEN SQLSTATE 'P1008' THEN NULL;
    END;
    ASSERT (SELECT count(*)=1 FROM payment.result_outbox WHERE stream_id=oid);
    ASSERT core.finish_capture(oid,key_op,'CAPTURED',115000)='PREPARING';
    RAISE NOTICE 'OK. Два уведомления банка, одно списание 115000 копеек';

    ASSERT payment.reserve('RU','bank','refund-a',oid,'refund',40000,'RUB');
    ASSERT payment.receive_result('RU','bank','evt-3','refund-a',oid,'refund',40000,'RUB',true);
    ASSERT payment.reserve('RU','bank','refund-b',oid,'refund',75000,'RUB');
    BEGIN
        PERFORM payment.reserve('RU','bank','refund-c',oid,'refund',1,'RUB');
        RAISE EXCEPTION 'Возврат сверх остатка';
    EXCEPTION WHEN SQLSTATE 'P1005' THEN NULL;
    END;
    ASSERT payment.receive_result('RU','bank','evt-4','refund-b',oid,'refund',75000,'RUB',true);
    ASSERT (SELECT refunded_minor=115000 AND refund_pending=0 AND captured_minor=115000
            FROM payment.balances WHERE order_id=oid);
    RAISE NOTICE 'OK. Возвраты 40000 и 75000, остаток 0 копеек';
END $$;
ROLLBACK;
