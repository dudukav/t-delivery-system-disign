# T-Delivery — System Design

Командный проект, 4 участника. Цель — спроектировать международную платформу доставки от оформления заказа до передачи клиенту, учитывая рост нагрузки, особенности регионов и ограничения команды.

Документация ведётся в Markdown, диаграммы — в Mermaid. Документы содержат заготовки для заполнения командой.

## Оглавление

| Раздел | Документ |
| --- | --- |
| Постановка задачи, FR, NFR и допущения | [Требования](docs/requirements.md) |
| Границы системы и общая архитектура | [Архитектура платформы](docs/architecture/overview.md) |
| Детализация ключевых компонентов | [Заказы](docs/architecture/orders.md), [Каталог](docs/architecture/catalog.md), [Логистика](docs/architecture/logistics.md) |
| Расчёт ресурсов | [Сводка и расчёты по направлениям](docs/capacity/README.md) |
| Основные сценарии | [Заказы](docs/flows/orders.md), [Каталог](docs/flows/catalog.md), [Логистика](docs/flows/logistics.md) |
| Проблемы и обработка ошибок | [Реестр проблем](docs/problems/README.md) |
| Архитектурные решения (ADR) | [Реестр ADR](docs/adr/README.md) |
| Безопасность, наблюдаемость, эксплуатация и миграция | [План эксплуатации](docs/operations/platform.md) |
| Проверка по критериям задания | [Чек-лист готовности](docs/review-checklist.md) |

## Направления команды

| Направление | Основной Issue | Документ направления |
| --- | --- | --- |
| Заказы, платежи и лояльность (FR2, FR3, FR6) | [#1](https://github.com/dudukav/t-delivery-system-disign/issues/1) | [orders.md](docs/domains/orders.md) |
| Каталог, поиск и ценообразование (FR1, NFR1–2) | [#2](https://github.com/dudukav/t-delivery-system-disign/issues/2) | [catalog.md](docs/domains/catalog.md) |
| Matching, логистика и real-time (FR4–5) | [#3](https://github.com/dudukav/t-delivery-system-disign/issues/3) | [logistics.md](docs/domains/logistics.md) |
| Инфраструктура и надёжность (NFR3–6) | [#4](https://github.com/dudukav/t-delivery-system-disign/issues/4) | [platform.md](docs/domains/platform.md) |

Подзадачи и исполнители ведутся в [GitHub Issues](https://github.com/dudukav/t-delivery-system-disign/issues).

## Как работать с документацией

1. Согласуйте требования, допущения, общую архитектуру, контракты API и события с зависимыми направлениями.
2. Найдите своё направление и ссылки на документы по подзадачам. Заполните соответствующие разделы и обновите ссылки при добавлении новых файлов.
3. Описывайте диаграммы в Mermaid (flowchart, sequenceDiagram, stateDiagram-v2, erDiagram). Подписывайте связи, направления и протоколы. Для сложных схем добавляйте легенду.
4. Числа сопровождайте формулами, допущениями и единицами измерения. Предварительные технологии и архитектурные решения обозначайте как предложения.
5. Свяжите результат с issue в PR. Статусы доски: Todo → In Progress → In Review → Done. Результат проверяет участник другого направления.
6. Перед защитой пройдите [чек-лист критериев](docs/review-checklist.md), проверьте согласованность документации и подготовьте общий рассказ на пять минут.

Репозиторий публичный. Используйте вымышленные значения для секретов и персональных данных.
