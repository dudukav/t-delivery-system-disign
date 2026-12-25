"""Модель нагрузки T-Delivery. Python 3.10+, без внешних зависимостей."""
import argparse
import json
from dataclasses import asdict, dataclass
from math import ceil, isfinite
from pathlib import Path

# В контрольном всплеске на верхней ступени 450 попыток на 301 заказ.
STRESS_REPLAYS = 450 - 301


@dataclass(frozen=True)
class Inputs:
    messages: float = 12.0
    message_bytes: int = 800
    reads: float = 6.0
    repeat: float = 0.15
    online: float = 0.8
    captures: float = 0.6
    refunds: float = 0.04
    loyalty: float = 0.4
    # Доли от заказов, кроме revisions (на резерв) и reversals (проводок на заказ).
    revisions: float = 0.0
    cashback: float = 0.0
    referrals: float = 0.0
    reversals: float = 0.0
    coupon_share: float = 0.0
    cache_hit: float = 0.9
    hot_days: int = 30
    hot_market: float = 0.6
    peak: float = 4.0
    broker_days: int = 3
    inbox_days: int = 7
    copies: int = 4
    fanout: float = 2.0
    business_bytes: int = 4000
    delivery_minutes: int = 35
    checkout_bytes: int = 4000
    status_bytes: int = 2000
    psp_bytes: int = 3000
    inbox_bytes: int = 96
    active_bytes: int = 2000
    outbox_days: int = 3
    kafka_replicas: int = 3
    search_ratio: float = 15.0
    search_limit: int = 13000
    couriers: int = 50000
    slot_minutes: float = 15.0
    batch: int = 3
    gps_seconds: float = 3.0
    gps_mean_share: float = 0.27
    gps_http_bytes: int = 600
    gps_event_bytes: int = 240
    gps_hours: int = 24
    checkout_cpu_ms: float = 8.0
    status_cpu_ms: float = 2.0
    delivery_cpu_ms: float = 1.0
    psp_checks: float = 0.0

    def __post_init__(self):
        for key, val in asdict(self).items():
            allowed = (int,) if type(getattr(Inputs, key)) is int else (int, float)
            if type(val) not in allowed:
                raise ValueError(f"Проверьте тип параметра {key}")

            if val < 0 or val > 10**15 or not isfinite(val):
                raise ValueError("Параметры должны быть конечными числами в диапазоне 0–10¹⁵")
        if not (self.refunds <= self.online <= 1 and self.captures <= self.online
                and max(self.loyalty, self.cashback, self.referrals,
                        self.coupon_share, self.cache_hit, self.gps_mean_share) <= 1
                and 0 < self.hot_market <= 1):
            raise ValueError("Проверьте доли клиентов и операций")
        if min(self.messages, self.message_bytes, self.peak, self.broker_days,
               self.inbox_days, self.hot_days, self.copies, self.fanout,
               self.business_bytes, self.delivery_minutes, self.checkout_bytes,
               self.status_bytes, self.psp_bytes, self.inbox_bytes, self.active_bytes,
               self.outbox_days, self.kafka_replicas, self.search_limit,
               self.couriers, self.batch, self.gps_http_bytes, self.gps_event_bytes,
               self.gps_hours) < 1 or min(self.slot_minutes, self.gps_seconds,
               self.search_ratio, self.checkout_cpu_ms, self.status_cpu_ms,
               self.delivery_cpu_ms) <= 0:
            raise ValueError("Размер, количество и срок должны быть положительными")


def read_scenario(path):
    """Профиль содержит только изменённые коэффициенты."""
    def unique_keys(items):
        result = {}
        for k, v in items:
            if k in result:
                raise ValueError(f"Повтор параметра {k}")
            result[k] = v
        return result

    data = json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=unique_keys)
    if not isinstance(data, dict):
        raise ValueError("Профиль должен быть объектом JSON")
    unknown = set(data) - set(asdict(Inputs()))
    if unknown:
        raise ValueError("Неизвестные параметры: " + ", ".join(sorted(unknown)))
    return data


def app_cpu(unique, attempts, x):
    """Занятые ядра для заявок, чтений и обработки сообщений всех рынков."""
    if not 0 <= unique <= attempts:
        raise ValueError("Новых заказов не может быть больше числа попыток")
    downstream_ms = x.reads * x.status_cpu_ms + x.messages * x.fanout * x.delivery_cpu_ms
    return (attempts * x.checkout_cpu_ms + unique * downstream_ms) / 1000


def per_zone(cpu, x):
    """Две зоны из трёх держат поток рынка при целевой загрузке 60%."""
    return ceil(cpu * x.hot_market / (2 * 0.6))


def forecast(daily, x=Inputs()):
    if type(daily) is not int or daily <= 0:
        raise ValueError("Число заказов должно быть целым положительным")
    avg = daily / 86400
    peak = avg * x.peak
    attempts = peak * (1 + x.repeat)
    psp = peak * (x.online + x.captures + x.refunds + x.psp_checks)
    events = peak * x.messages
    payload = daily * x.messages * x.message_bytes / 1e9
    business = daily * x.business_bytes / 1e9
    inbox = daily * x.messages * x.fanout * x.inbox_bytes / 1e9
    # Временные таблицы и журнал состояния имеют разные сроки хранения.
    primary = 1.5 * (business * x.hot_days + payload * x.outbox_days + inbox * x.inbox_days)
    wal = 2 * 1.5 * (business + payload + inbox)
    working = peak * x.delivery_minutes * 60
    broker_mb = events * x.message_bytes / 1e6
    cpu = app_cpu(peak, attempts, x)
    wal_peak = wal * 1000 * x.peak / 86400
    campaign = avg * 100
    # Верхняя граница при полном приёме. Входной пик длится 15 минут.
    campaign_attempts = campaign * (1 + x.repeat)
    campaign_cpu = app_cpu(campaign, campaign_attempts, x)
    campaign_orders = campaign * 900
    stress_unique = ceil(peak * 1.3)
    stress_attempts = stress_unique + STRESS_REPLAYS
    rounds, tail = divmod(STRESS_REPLAYS, stress_unique)
    # Повторы не создают новых проводок. Пересчёт заменяет резерв целиком.
    holds = peak * x.loyalty
    adjustments = holds * x.revisions
    credits = peak * (x.cashback + 2 * x.referrals)
    corrections = peak * x.reversals
    searches = campaign * x.search_ratio
    # GPS идёт в отдельный топик. Сеть считаем по запросу, диск по записи Kafka.
    gps_peak = x.couriers / x.gps_seconds
    gps_records = gps_peak * x.gps_hours * 3600 * x.kafka_replicas * 1.2
    return dict(
        orders_day=daily, mean=avg, peak=peak, attempts=attempts,
        reads=peak * x.reads, psp=psp, loyalty=2 * holds,
        hold_revisions=adjustments, point_credits=credits, point_reversals=corrections,
        point_operations=2 * holds + adjustments + credits + corrections,
        campaign_coupon_attempts=campaign * x.coupon_share,
        campaign_mask_checks=searches, campaign_index_queries=searches * (1 - x.cache_hit),
        events_day=daily * x.messages, events_mean=avg * x.messages,
        events=events, deliveries=events * x.fanout,
        backlog_60s=events * 60, recovery_per_s=events * 1.5,
        campaign=campaign, campaign_messages=campaign * x.messages,
        campaign_with_repeats=campaign_attempts,
        campaign_orders_15m=campaign_orders,
        campaign_kafka_gb_15m=campaign_orders * x.messages * x.message_bytes
                              * x.kafka_replicas * 1.2 / 1e9,
        campaign_api_mb_s=(campaign_attempts * x.checkout_bytes
                           + campaign * x.reads * x.status_bytes) / 1e6,
        campaign_cpu_busy=campaign_cpu,
        # Весь всплеск в одном городе. После отказа зоны остаётся две из трёх.
        campaign_vcpu_zone=ceil(campaign_cpu / (2 * .60)),
        campaign_couriers=ceil(campaign * min(x.slot_minutes * 60, 900) / x.batch),
        campaign_wal_mbit_s=wal * 1000 * 8 * 100 / 86400,
        campaign_psp=campaign * (x.online + x.captures + x.refunds + x.psp_checks),
        campaign_search=searches,
        campaign_search_min_hit=max(0, 1 - x.search_limit / searches),
        search_model=peak * x.search_ratio, business_gb_day=business, outbox_gb_day=payload,
        inbox_gb_day=inbox, primary_gb=primary, provisioned_gb=primary * x.copies / 0.75,
        wal_gb_day=wal, archive_wal_gb=wal * 7,
        kafka_gb=payload * x.broker_days * x.kafka_replicas * 1.2,
        api_mb_s=(attempts * x.checkout_bytes + peak * x.reads * x.status_bytes) / 1e6,
        psp_mb_s=psp * x.psp_bytes / 1e6, kafka_mb_s=broker_mb,
        kafka_total_mb_s=broker_mb * (x.kafka_replicas + x.fanout),
        wal_link_mb_s=wal_peak, wal_backlog_120s_mb=wal_peak * 120,
        wal_catchup_120s_mbit_s=wal_peak * 2 * 8,
        active=working, redis_gb=working * x.active_bytes * 1.5 * 2 / 1e9,
        pg_cache_gb=primary * 0.10, vcpu_busy=cpu,
        market_peak=peak * x.hot_market,
        market_api_vcpu=3 * per_zone(cpu * 1.3, x),
        unique_with_reserve=stress_unique,
        slots_15min=peak * 15 * 60,
        slots_required=peak * x.slot_minutes * 60,
        slots_per_courier=peak * x.slot_minutes * 60 / x.couriers,
        courier_capacity=x.couriers * x.batch / (x.slot_minutes * 60),
        couriers_needed=ceil(peak * x.slot_minutes * 60 / x.batch),
        gps_per_s=gps_peak, gps_mean_per_s=gps_peak * x.gps_mean_share,
        gps_http_mb_s=gps_peak * x.gps_http_bytes / 1e6,
        gps_kafka_mean_gb=gps_records * x.gps_mean_share * x.gps_event_bytes / 1e9,
        gps_kafka_peak_gb=gps_records * x.gps_event_bytes / 1e9,
        recovery_deliveries=events * 1.5 * x.fanout,
        overload_attempts=stress_attempts,
        replay_rounds=rounds,
        replay_tail=tail,
        overload_cpu_zone=per_zone(app_cpu(stress_unique, stress_attempts, x), x),
    )


TABLES = [
    ("Запросы и операции в секунду", [
        ("Заказы, среднее", "mean"), ("Заказы, пик", "peak"),
        ("Оформления с повторами", "attempts"), ("Чтения статуса", "reads"),
        ("Вызовы PSP", "psp"), ("Движения резервов баллов", "loyalty"),
        ("Сообщения, среднее", "events_mean"), ("Сообщения, пик", "events"),
        ("Доставки потребителям", "deliveries"),
        ("Новые ключи оформления при ×100", "campaign"),
        ("Запросы оформления с повторами при ×100", "campaign_with_repeats")]),
    ("Хранение и память", [
        ("Деловые записи, ГБ/сутки", "business_gb_day"),
        ("Outbox, ГБ/сутки", "outbox_gb_day"), ("Inbox, ГБ/сутки", "inbox_gb_day"),
        ("PostgreSQL, основные данные и индексы, ГБ", "primary_gb"),
        ("Диски БД с копиями и запасом, ГБ", "provisioned_gb"),
        ("WAL, ГБ/сутки", "wal_gb_day"), ("Kafka, ГБ", "kafka_gb"),
        ("Горячие страницы БД, ГБ", "pg_cache_gb"),
        ("Redis с репликой, ГБ", "redis_gb")]),
    ("Пиковый трафик, МБ/с", [
        ("Оформление и чтения", "api_mb_s"), ("Обмен с PSP", "psp_mb_s"),
        ("Запись в Kafka", "kafka_mb_s"), ("Весь обмен с Kafka", "kafka_total_mb_s"),
        ("WAL на одну реплику", "wal_link_mb_s")]),
]


def display(n):
    return f"{n:,.2f}".replace(",", " ").replace(".", ",")


def markdown(rows):
    for title, items in TABLES:
        yield "| " + title + " | " + " | ".join(f"{r['orders_day']:,}".replace(",", " ") for r in rows) + " |"
        yield "|---|" + "---:|" * len(rows)
        for label, key in items:
            yield "| " + label + " | " + " | ".join(display(r[key]) for r in rows) + " |"
        yield ""


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--daily", nargs="+", type=int, default=[1500000, 3000000, 5000000])
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--check", action="store_true", help="Сверить таблицы в orders.md")
    parser.add_argument("--config", type=Path, help="Профиль JSON. Явные флаги имеют приоритет")
    for name, value in asdict(Inputs()).items():
        parser.add_argument("--" + name.replace("_", "-"), default=None, type=type(value))
    args = parser.parse_args()
    try:
        params = read_scenario(args.config) if args.config else {}
        params.update({k: vars(args)[k] for k in asdict(Inputs()) if vars(args)[k] is not None})
        inputs = Inputs(**params)
        rows = [forecast(n, inputs) for n in args.daily]
    except (OSError, ValueError, OverflowError, ZeroDivisionError) as exc:
        parser.error(str(exc))
    rendered = "\n".join(markdown(rows))
    if args.check:
        source = Path(__file__).with_name("orders.md").read_text(encoding="utf-8").replace("\u00a0", " ")
        if any(table not in source for table in rendered.strip().split("\n\n")):
            raise SystemExit("Таблицы в orders.md расходятся с параметрами модели")
        print("OK · 3 таблицы совпадают с расчётом")
    else:
        print(json.dumps({"inputs": asdict(inputs), "rows": rows}, indent=2, allow_nan=False) if args.json else rendered)
