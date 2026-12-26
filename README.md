# T-Delivery · архитектура доставки еды

**[Открыть интерактивную доску T-Delivery в Unidraw](https://unidraw.io/app/board/6da0790e887616f47f7e?allow_guest=true)**

## Общая схема

[![T-Delivery в Unidraw. API Gateway передаёт отклик курьера и запросы на выдачу в Matching](docs/architecture/unidraw-overview.jpg)](docs/architecture/unidraw-overview.jpg)

[Открыть скриншот Unidraw в полном размере](docs/architecture/unidraw-overview.jpg) · [UML-диаграмма заказа](#заказ-с-оплатой-картой) · [Проследить один заказ](docs/architecture/order-walkthrough.md)

<details>
<summary>Общая схема в Mermaid</summary>

```mermaid
flowchart TB
    Client([Клиент]) <-->|Заказ и карта| GW["API Gateway<br/>HTTPS и WSS через L7"]
    Kitchen([Ресторан]) <-->|Меню, заказ и выдача| GW
    Courier([Курьер]) <-->|Доставка и GPS| GW

    GW -->|Поиск| Search["Catalog Search<br/>FastAPI"]
    GW <-->|Заказ и меню| Core["Django Core<br/>Цена, заказ и баллы"]
    GW -->|Координаты| Track["Tracking<br/>FastAPI"]
    GW -->|Отклик, разрешение и забор| Match["Matching<br/>Назначение и выдача"]

    Search -->|Поиск блюд| Index[(OpenSearch)]
    Search -->|Наличие| Mask[("Redis<br/>Стоп-лист")]
    Core -->|Транзакция| Orders[("PostgreSQL<br/>Заказы и outbox")]
    Orders -->|WAL| Replica[("Реплика<br/>Резервный ЦОД")]
    Core <-.->|Команды и события| Bus["Kafka<br/>Заказы"]
    Bus -.->|MenuChanged| Worker["Обновление меню"]
    Worker -->|Запреты| Mask
    Worker -->|Индекс| Index
    Bus <-.->|Платежи| Pay["Payment<br/>Оплата и возвраты"]
    Pay -->|Операции| Money[("PostgreSQL<br/>Платежи")]
    Pay <-->|Запрос и webhook<br/>через L7| Bank(["Банк или M-Pesa"])
    Bus <-.->|Назначение и забор| Match
    Match -->|Рейсы и слоты| Trips[("PostgreSQL<br/>Доставка")]

    Track -.->|Точки| GPS["Kafka GPS"]
    GPS -.->|Поток координат| Geo["Tracking<br/>Позиция и ETA"]
    Geo -->|Запись| Positions[("Redis<br/>Геоданные")]
    Match -->|Кто рядом| Positions
    Positions -->|Позиция| Fan["Подписки<br/>через шлюз"]
    Fan -->|WSS| Map([Карта клиента])
```

</details>

Показана площадка страны ресторана. Овал обозначает участника, прямоугольник — сервис или брокер, цилиндр — хранилище. Сплошные стрелки показывают запросы и передачу данных, пунктирные — сообщения через Kafka. Два наконечника означают обмен в обе стороны.

[Запросы и события](docs/architecture/c4-container.md) · [Запустить пример в PostgreSQL](docs/domains/orders.md#проверка-на-своём-компьютере)

## Что происходит с заказом

Клиент в Казани выбрал пиццу за 700 ₽ и суп за 500 ₽. Доставка стоит 100 ₽. Промокод даёт скидку 100 ₽, ещё 50 ₽ клиент оплачивает баллами. На карте нужно заблокировать **1 150 ₽**.

1. **Поиск.** OpenSearch находит блюда, Redis отсеивает недоступные позиции. При оформлении Django Core ещё раз проверяет меню и цену. Если суп уже закончился, клиент видит, что изменилось. Банк пока не получил запроса.
2. **Оплата.** Core записывает заказ, резерв баллов и команду оплаты в одной транзакции. Банк блокирует деньги. Ресторан подтверждает состав, затем Payment запрашивает списание. Только после подтверждения списания и проверки срока резерва Core разрешает готовить и запускает поиск курьера.
3. **Доставка.** Matching закрепляет место в рейсе. Курьер забирает готовый заказ по одноразовому разрешению. Tracking передаёт позицию и прогноз на карту. После вручения Core фиксирует доставку, а Payment рассчитывает выплаты ресторану и курьеру.

Если кухня убрала суп до готовки, скидка пропадает. С согласия клиента с карты спишут 750 ₽, а оставшиеся 400 ₽ разблокируют. Если суп пропал из уже оплаченной доставки, клиенту вернут **437,33 ₽ и 21 балл**. [Почему суммы разные](docs/architecture/order-walkthrough.md#почему-суммы-за-суп-разные).

## Заказ с оплатой картой

[![От оформления заказа до вручения](docs/architecture/unidraw-order.jpg)](docs/architecture/unidraw-order.jpg)

На диаграмме последовательности показаны участники и их действия. Запросы приложений проходят через API Gateway. Core, Payment и Matching обмениваются командами и событиями через Kafka. Шлюз и брокер показаны на [общей схеме](#общая-схема).

<details>
<summary>UML-диаграмма заказа с вариантами оплаты и отмены</summary>

```mermaid
sequenceDiagram
    actor C as Клиент
    participant O as Django Core
    participant R as Ресторан
    participant P as Payment
    participant B as Банк
    participant M as Matching
    actor D as Курьер

    C->>O: POST /v1/orders
    O->>O: Сохранить заказ, резерв и команду оплаты
    alt Резерв подтвердил запись за 250 мс
        O-->>C: 201 и номер заказа
    else Подтверждение задержалось
        O-->>C: 202 и ссылка на проверку
        C->>O: GET /v1/checkout-attempts/{ref}
        O-->>C: 200 и тот же номер после подтверждения
    end
    O-)P: PaymentStart
    P->>B: Заблокировать 1 150 ₽
    B-->>P: Сумма заблокирована
    P-)O: PaymentAuthorized
    O->>R: Подтвердите состав
    R->>O: Заказ принят, указано время готовности
    O-)P: CaptureRequested
    P->>B: Списать 1 150 ₽

    alt Банк подтвердил списание, резерв действует
        B-->>P: Списано
        P-)O: PaymentCaptured
        par Кухня
            O-)R: PrepareAllowed
            R->>O: Заказ готов
            O-)M: OrderReady
        and Назначение
            O-)M: DispatchRequested
            M->>D: Предложение
            D->>M: POST /v1/offers/{id}/decision · принять заказ
            M-)O: AssignmentAccepted
        end
        O-->>R: Номер назначения и поколение
        R->>M: POST /v1/assignments/{id}/handoff-permits
        M-->>R: 201, одноразовый код и срок действия
        R->>D: Показать QR-код при выдаче
        D->>M: POST /v1/assignments/{id}/pickups
        M-->>D: 200, подтверждение забора
        M-)O: PickupConfirmed
        D->>O: Подтвердить вручение
        O-->>C: Заказ доставлен
        O-)P: OrderDelivered
    else Ответ задержался, отмена прошла первой
        C->>O: Отменить заказ
        O->>O: Освободить резерв
        O-->>C: Заказ отменён
        O-)P: CaptureReconciliationRequested
        B-->>P: Списание подтверждено
        P-)O: PaymentCaptured
        O-)P: RefundRequested
        P->>B: Вернуть деньги по исходному списанию
        B-->>P: Возврат подтверждён
        P-)O: RefundSettled
        O-->>C: Деньги возвращены
        Note over O,M: Не запускаем готовку и поиск курьера
    end
```

</details>

[Ошибки и задержки](docs/architecture/unidraw-errors.jpg) · [Если банк не ответил](docs/flows/order-saga.md#банк-отклонил-оплату-или-не-ответил) · [Если клиент получил 202 вместо номера](docs/architecture/order-walkthrough.md) · [Выдача по QR-коду](docs/domains/logistics.md#как-ресторан-выдаёт-заказ) · [Проверки отмены и повторов](docs/flows/saga-test.sql)

## Как растёт платформа

Начинаем с Django и PostgreSQL в Москве. Заказы, цены и баллы остаются в одной транзакции. Поиск и трекинг выносим в сервисы на FastAPI. Затем каждый рынок получает свою площадку и резерв. Города одной страны используют общую инфраструктуру. [Этапы переезда и отката](docs/operations/reliability.md) · [Выбор стека](docs/adr/004-http-services.md).

[![Инфраструктура одной страны. Основная и резервная площадки, репликация и мониторинг](docs/architecture/unidraw-infrastructure.jpg)](docs/architecture/unidraw-infrastructure.jpg)

При 5 млн заказов в сутки в обед ожидаем 231 заказ/с. Если один заказ занимает место в сумке 15 минут, 50 000 курьеров с тремя местами смогут доставлять в среднем до 167 заказов/с. Поэтому до оплаты проверяем доступность кухни и курьеров по району. [Расчёт и границы модели](docs/capacity/platform.md).

[Нагрузка и условия эксплуатации](docs/architecture/unidraw-capacity.jpg)

## Где найти детали

- [Задание](docs/requirements.md), [требования и допущения](docs/design-assumptions.md), [участники и границы системы](docs/architecture/c4-context.md).
- [Сервисы и хранилища](docs/architecture/c4-container.md), [компоненты](docs/architecture/c4-component.md), [API и связи между таблицами](docs/domains/order-api.md).
- [Поиск и цены](docs/domains/catalog.md), [заказы](docs/domains/orders.md), [баллы](docs/domains/promo-loyalty.md), [платежи](docs/domains/payments.md), [доставка](docs/domains/logistics.md).
- [Сценарии отказов](docs/problems/platform.md), [отмена и возврат после сбоя связи](docs/flows/diagrams/payment-cancellation.png), [безопасность и различия рынков](docs/domains/platform.md#изоляция-данных-и-доступ).
- [Модель нагрузки](docs/capacity/orders.md), [SLO](docs/operations/slo.md), [правила Prometheus и панель города](docs/operations/monitoring/README.md), [архитектурные решения](docs/adr/).
- [Все разделы проекта](docs/README.md) · [Задачи команды](https://github.com/dudukav/t-delivery-system-disign/issues).
