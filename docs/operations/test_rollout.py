"""Исполняемый пример решения для одной версии на одном рынке."""
import unittest


PROBE_PERIOD = 15
PROBE_TIMEOUT = 5


def decision(probes, *, canary=(0, 100), control=(0, 100), p95_ms=(900, 900),
             duplicate=False):
    """Последние два плановых запуска, ошибки и запросы за минуту, два окна p95."""
    if duplicate or probes == ("failed", "failed"):
        return "rollback"
    errors, requests = canary
    baseline, total = control
    enough = min(requests, total) >= 100
    # Сравниваем доли без округления на границе в один процентный пункт.
    if enough and 100 * (errors * total - baseline * requests) >= requests * total:
        return "rollback"
    if None not in p95_ms and min(p95_ms) >= 2000:
        return "rollback"
    if not enough or None in p95_ms or probes != ("ok", "ok"):
        return "hold"
    return "observe"


class Rollout(unittest.TestCase):
    def test_probe_timeouts(self):
        # Сбой сразу после удачной проверки. Старт по расписанию, без ожидания алерта.
        probes = ("ok", "ok")
        for n in (1, 2):
            probes = probes[1], "failed"
            if decision(probes) == "rollback":
                break
        else:
            self.fail("Откат не начался")
        detected = n * PROBE_PERIOD + PROBE_TIMEOUT
        self.assertEqual(detected, 35)
        self.assertLessEqual(detected, 60)
        self.assertLess(detected + 3 * 60, 300)

    def test_gap_and_recovery_break_the_streak(self):
        for pair in (("ok", "failed"), ("failed", None), (None, "failed"), ("failed", "ok")):
            self.assertEqual(decision(pair), "hold")
        self.assertEqual(decision(("ok", "ok")), "observe")

    def test_duplicate_overrides_missing_data(self):
        self.assertEqual(decision((None, None), duplicate=True, canary=(0, 0)), "rollback")

    def test_relative_error_rate_and_sample_size(self):
        ok = ("ok", "ok")
        self.assertEqual(decision(ok, canary=(4, 200), control=(1, 100)), "rollback")
        self.assertEqual(decision(ok, canary=(3, 200), control=(1, 100)), "observe")
        self.assertEqual(decision(ok, canary=(3, 99)), "hold")
        self.assertEqual(decision(ok, canary=(3, 100), control=(0, 99)), "hold")

    def test_two_complete_latency_windows(self):
        self.assertEqual(decision(("ok", "ok"), p95_ms=(2000, 1999)), "observe")
        self.assertEqual(decision(("ok", "ok"), p95_ms=(None, 2100)), "hold")
        self.assertEqual(decision((None, None), p95_ms=(2000, 2000)), "rollback")


if __name__ == "__main__":
    unittest.main()
