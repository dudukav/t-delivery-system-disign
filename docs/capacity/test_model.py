"""Запуск из корня: python3 -B docs/capacity/test_model.py."""
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from model import read_scenario, Inputs, app_cpu, forecast, markdown, per_zone


class Capacity(unittest.TestCase):
    def test_orders_and_effects(self):
        r = forecast(5_000_000)
        self.assertAlmostEqual(r["peak"], 5_000_000 / 21_600)
        self.assertAlmostEqual(r["attempts"], 5_750_000 / 21_600)
        self.assertAlmostEqual(r["psp"], 7_200_000 / 21_600)
        self.assertAlmostEqual(r["loyalty"], 4_000_000 / 21_600)
        self.assertEqual(r["events_day"], 60_000_000)
        self.assertEqual(r["unique_with_reserve"], 301)
        self.assertAlmostEqual(r["campaign_messages"], 60_000_000 / 864)
        self.assertAlmostEqual(r["campaign_with_repeats"], 5_750_000 / 864)
        self.assertAlmostEqual(r["campaign_psp"], 7_200_000 / 864)
        self.assertAlmostEqual(r["campaign_search"], 75_000_000 / 864)
        self.assertAlmostEqual(r["campaign_search_min_hit"], .85024)
        self.assertEqual(forecast(1000)["campaign_search_min_hit"], 0)
        self.assertAlmostEqual(r["recovery_per_s"] * 120, r["events"] * 180)

    def test_campaign_table_separates_new_keys_from_http_replays(self):
        rows = [forecast(n) for n in (1_500_000, 3_000_000, 5_000_000)]
        table = list(markdown(rows))
        self.assertIn("| Новые ключи оформления при ×100 | 1 736,11 | 3 472,22 | 5 787,04 |", table)
        self.assertIn("| Запросы оформления с повторами при ×100 | 1 996,53 | 3 993,06 | 6 655,09 |", table)
        no_retries = forecast(5_000_000, Inputs(repeat=0))
        self.assertEqual(no_retries["campaign"], no_retries["campaign_with_repeats"])
        for key in ("campaign", "campaign_psp", "campaign_messages", "campaign_orders_15m"):
            self.assertEqual(no_retries[key], rows[-1][key])
        self.assertLess(no_retries["campaign_api_mb_s"], rows[-1]["campaign_api_mb_s"])

    def test_campaign_full_admission(self):
        r = forecast(5_000_000)
        self.assertAlmostEqual(r["campaign_orders_15m"], 5_000_000 * 100 / 96)
        self.assertAlmostEqual(r["campaign_kafka_gb_15m"], 180)
        self.assertAlmostEqual(r["campaign_api_mb_s"], r["api_mb_s"] * 25)
        self.assertAlmostEqual(r["campaign_cpu_busy"], r["vcpu_busy"] * 25)
        self.assertEqual(r["campaign_vcpu_zone"], 218)
        self.assertEqual(r["campaign_couriers"], 1_736_112)
        self.assertAlmostEqual(r["campaign_wal_mbit_s"], r["wal_link_mb_s"] * 8 * 25)
        skew = forecast(5_000_000, Inputs(hot_market=.8, peak=2, slot_minutes=30))
        for name in ("campaign_cpu_busy", "campaign_vcpu_zone", "campaign_couriers"):
            self.assertEqual(skew[name], r[name])
        fast = forecast(5_000_000, Inputs(slot_minutes=6))
        self.assertEqual(fast["campaign_couriers"], 694445)

    def test_storage_and_traffic(self):
        r = forecast(5_000_000)
        self.assertAlmostEqual(r["primary_gb"], 900 + 216 + 120.96)
        self.assertAlmostEqual(r["provisioned_gb"], 6597.12)
        self.assertAlmostEqual(r["kafka_gb"], 518.4)
        self.assertAlmostEqual(r["wal_gb_day"], 238.56)
        self.assertAlmostEqual(r["kafka_total_mb_s"], 240_000 / 21_600)
        self.assertAlmostEqual(r["wal_link_mb_s"], 238_560 / 21_600)
        self.assertAlmostEqual(r["wal_backlog_120s_mb"], 1325 + 1 / 3)
        self.assertAlmostEqual(r["wal_catchup_120s_mbit_s"] / 8 * 120,
                               r["wal_backlog_120s_mb"] + r["wal_link_mb_s"] * 120)
        self.assertAlmostEqual(r["api_mb_s"], 83_000 / 21_600)
        self.assertAlmostEqual(r["redis_gb"], 35 / 12)

    def test_retries_are_not_more_orders(self):
        a, b = forecast(1_500_000), forecast(1_500_000, Inputs(repeat=1))
        self.assertGreater(b["attempts"], a["attempts"])
        for k in ("events", "psp", "loyalty", "primary_gb"):
            self.assertEqual(a[k], b[k])
        # 301 новое оформление и 149 повторов. Запас уже в самом потоке.
        x = Inputs()
        cpu = app_cpu(301, 450, x)
        self.assertAlmostEqual(cpu, 14.436)
        self.assertEqual(per_zone(cpu, x), 8)
        self.assertEqual(per_zone(cpu, Inputs(hot_market=.8)), 10)

    def test_fixed_replay_plan(self):
        for daily, orders, attempts, rounds, tail in (
            (1_500_000, 91, 240, 1, 58),
            (3_000_000, 181, 330, 0, 149),
            (5_000_000, 301, 450, 0, 149),
        ):
            for repeat in (0, .15, 1):
                with self.subTest(daily=daily, repeat=repeat):
                    inputs = Inputs(repeat=repeat)
                    r = forecast(daily, inputs)
                    self.assertAlmostEqual(r["attempts"], r["peak"] * (1 + repeat))
                    self.assertAlmostEqual(r["campaign_with_repeats"], daily / 864 * (1 + repeat))
                    self.assertEqual(r["unique_with_reserve"], orders)
                    self.assertEqual(r["overload_attempts"], attempts)
                    self.assertEqual((r["replay_rounds"], r["replay_tail"]), (rounds, tail))
                    self.assertEqual(orders * (1 + rounds) + tail, attempts)
                    cpu = app_cpu(orders, attempts, inputs)
                    self.assertEqual(r["overload_cpu_zone"], per_zone(cpu, inputs))

    def test_local_mix_and_skew(self):
        self.assertAlmostEqual(forecast(21_600, Inputs(online=.75, captures=.05))["psp"], .84)
        self.assertEqual(forecast(5_000_000)["market_api_vcpu"], 21)
        self.assertEqual(forecast(5_000_000, Inputs(hot_market=.8))["market_api_vcpu"], 30)
        self.assertGreater(forecast(5_000_000)["slots_per_courier"], 3)
        self.assertLess(forecast(3_000_000)["slots_per_courier"], 3)

    def test_sensitivity(self):
        r = forecast(5_000_000, Inputs(messages=18))
        self.assertAlmostEqual(r["kafka_gb"], 777.6)
        self.assertAlmostEqual(forecast(5_000_000, Inputs(copies=3))["provisioned_gb"], 4947.84)
        for k in ("events", "psp", "loyalty", "primary_gb", "api_mb_s", "redis_gb"):
            self.assertAlmostEqual(forecast(3_000_000)[k], 2 * forecast(1_500_000)[k])

    def test_profile(self):
        params = read_scenario(Path(__file__).with_name("scenario.json"))
        r = forecast(5_000_000, Inputs(**params))
        self.assertAlmostEqual(r["deliveries"], 5_000_000 * 18 * 2.5 / 21_600)
        self.assertAlmostEqual(r["psp"], 5_000_000 * .86 / 21_600)
        self.assertAlmostEqual(r["kafka_gb"], 972)
        self.assertAlmostEqual(r["provisioned_gb"], 8169.6)
        self.assertEqual(r["couriers_needed"], 55556)
        self.assertEqual(r["gps_per_s"], 10000)
        self.assertEqual(r["overload_cpu_zone"], 10)

    def test_gps_storage_and_traffic(self):
        base = forecast(5_000_000)
        self.assertAlmostEqual(base["gps_mean_per_s"], 4500)
        self.assertAlmostEqual(base["gps_http_mb_s"], 10)
        self.assertAlmostEqual(base["gps_kafka_mean_gb"], 335.9232)
        self.assertAlmostEqual(base["gps_kafka_peak_gb"], 1244.16)
        large = forecast(5_000_000, Inputs(gps_event_bytes=600))
        self.assertAlmostEqual(large["gps_kafka_peak_gb"], 3110.4)
        self.assertEqual(large["gps_http_mb_s"], base["gps_http_mb_s"])
        self.assertEqual(large["kafka_gb"], base["kafka_gb"])

    def test_gps_retention_is_independent_of_business_events(self):
        base = forecast(5_000_000)
        short = forecast(5_000_000, Inputs(gps_hours=6, gps_http_bytes=900))
        self.assertAlmostEqual(short["gps_http_mb_s"], 15)
        self.assertEqual(short["kafka_gb"], base["kafka_gb"])
        slow = forecast(1_500_000, Inputs(gps_seconds=5, broker_days=6, kafka_replicas=2))
        for key in ("gps_kafka_mean_gb", "gps_kafka_peak_gb"):
            self.assertAlmostEqual(short[key], base[key] / 4)
            self.assertAlmostEqual(slow[key], base[key] * (3 / 5) * (2 / 3))

    def test_independent_retention(self):
        base = forecast(5_000_000)
        longer = forecast(5_000_000, Inputs(broker_days=6))
        self.assertAlmostEqual(longer["kafka_gb"], 2 * base["kafka_gb"])
        self.assertEqual(longer["primary_gb"], base["primary_gb"])
        pg = forecast(5_000_000, Inputs(outbox_days=4))
        self.assertAlmostEqual(pg["primary_gb"] - base["primary_gb"], 72)
        self.assertEqual(pg["kafka_gb"], base["kafka_gb"])

    def test_api_size_and_recovery(self):
        x = forecast(21600, Inputs(checkout_bytes=6000, status_bytes=500))
        self.assertAlmostEqual(x["api_mb_s"], (1.15 * 6000 + 6 * 500) / 1e6)
        self.assertEqual(x["recovery_deliveries"], 36)
        self.assertAlmostEqual(x["courier_capacity"], 150000 / 900)
        self.assertEqual(forecast(5_000_000)["overload_cpu_zone"], 8)
        self.assertEqual(forecast(5_000_000)["couriers_needed"], 69445)

    def test_invalid_profiles(self):
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "input.json"
            for text in ('[]', '{"typo":1}', '{"reads":3,"reads":4}', '{"repeat":NaN}',
                         '{"hot_days":1.5}', '{"peak":true}', '{"gps_seconds":0}',
                         '{"couriers":"50000"}', '{"checkout_bytes":null}'):
                path.write_text(text)
                with self.subTest(text=text), self.assertRaises(ValueError):
                    Inputs(**read_scenario(path))
        with self.assertRaises(ValueError):
            forecast(True)

    def test_benefits_per_100_orders(self):
        config = read_scenario(Path(__file__).with_name("benefits.json"))
        r = forecast(2_160_000, Inputs(**config, repeat=1))
        self.assertEqual(r["peak"], 100)
        self.assertEqual(r["loyalty"], 80)
        self.assertEqual(r["hold_revisions"], 2)
        self.assertAlmostEqual(r["point_credits"], 74)
        self.assertEqual(r["point_reversals"], 3)
        self.assertEqual(r["point_operations"], 159)
        self.assertEqual(r["campaign_coupon_attempts"], 500)
        self.assertAlmostEqual(forecast(5_000_000, Inputs(**config))["point_operations"],
                               368.05555556)

    def test_independent_benefits(self):
        r = forecast(21_600, Inputs(loyalty=0, revisions=2, referrals=1, reversals=2))
        self.assertEqual(r["point_operations"], 4)
        self.assertEqual(r["hold_revisions"], 0)
        baseline = forecast(21_600)
        self.assertEqual(baseline["point_operations"], baseline["loyalty"])
        for key in ("cashback", "referrals", "coupon_share", "cache_hit"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                Inputs(**{key: 1.01})

    def test_cache_does_not_skip_availability(self):
        for hit in (0, .7, .9, 1):
            r = forecast(5_000_000, Inputs(cache_hit=hit))
            self.assertAlmostEqual(r["campaign_mask_checks"], 86_805.55555556)
            self.assertAlmostEqual(r["campaign_index_queries"], (1 - hit) * r["campaign_search"])

    def test_invalid_load(self):
        for args in (dict(peak=0), dict(online=.25), dict(copies=0),
                     dict(gps_hours=0), dict(gps_mean_share=1.1), dict(gps_event_bytes=0),
                     dict(gps_http_bytes=0), dict(loyalty=1.1), dict(repeat=-1),
                     dict(peak=float("nan"))):
            with self.assertRaises(ValueError):
                Inputs(**args)
        with self.assertRaises(ValueError):
            forecast(0)
        with self.assertRaises(ValueError):
            app_cpu(301, 300, Inputs())


if __name__ == "__main__":
    unittest.main()
