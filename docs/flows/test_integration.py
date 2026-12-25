"""Исполняемые примеры контракта каталога и возврата по единицам товара."""
from itertools import permutations
import unittest


def card(dishes, query, ceiling, *, now, eta, limit=None, zone="a"):
    """Узкий пример поиска по названию блюда с ограничением цены."""
    if not any(query in name and price <= ceiling and available
               for name, price, available in dishes):
        return None
    minutes = None
    if eta is not None:
        source_zone, generated, estimate = eta
        if source_zone == zone and 0 <= now - generated < 60:
            minutes = estimate
    if limit is not None and (minutes is None or minutes > limit):
        return None
    return {"etaMinutes": minutes}


class RefundLine:
    """Одна строка заказа. Деньги в копейках, балл равен одному рублю."""
    def __init__(self, item, price, count, points):
        share, extra = divmod(points, count)
        self.free = {}
        for unit in range(1, count + 1):
            assigned = share + (unit <= extra)
            money = price - assigned * 100
            if money < 0:
                raise ValueError("Скидка больше цены")
            self.free[item, unit] = money, assigned
        self.saved = {}

    def refund(self, key, *, quantity=1, units=None):
        request = quantity, units
        if key in self.saved:
            original, result = self.saved[key]
            return result if request == original else 409
        selected = tuple(sorted(self.free)[:quantity]) if units is None else units
        if (quantity <= 0 or len(selected) != quantity or len(set(selected)) != quantity
                or any(unit not in self.free for unit in selected)):
            return 409
        portions = [self.free.pop(unit) for unit in selected]
        result = tuple(map(sum, zip(*portions)))
        self.saved[key] = request, result
        return result


class IntegrationExamples(unittest.TestCase):
    dishes = [('пицца', 700, True), ('суп', 300, True)]

    def test_price_and_text_must_match_one_available_dish(self):
        self.assertIsNone(card(self.dishes, 'пицца', 400, now=60, eta=None))
        self.assertIsNotNone(card(self.dishes, 'пицца', 700, now=60, eta=None))
        stopped = [('пицца', 700, False), self.dishes[1]]
        self.assertIsNone(card(stopped, 'пицца', 700, now=60, eta=None))

    def test_cached_eta_expires_at_sixty_seconds(self):
        cached = ('a', 100, 25)
        self.assertEqual(card(self.dishes, 'пицца', 700, now=159, eta=cached, limit=25),
                         {'etaMinutes': 25})
        for eta in (cached, None, ('b', 159, 25), ('a', 161, 25)):
            self.assertIsNone(card(self.dishes, 'пицца', 700, now=160, eta=eta, limit=25))
            self.assertEqual(card(self.dishes, 'пицца', 700, now=160, eta=eta),
                             {'etaMinutes': None})
        self.assertIsNone(card(self.dishes, 'пицца', 700, now=159, eta=cached, limit=24))

    def test_order_and_replays_preserve_total(self):
        for order in permutations((1, 2)):
            line = RefundLine('soup', 50000, 2, 1)
            for number in order:
                key = ('RU', 'order', f'r{number}')
                units = (('soup', number),)
                result = line.refund(key, units=units)
                self.assertEqual(result, (49900, 1) if number == 1 else (50000, 0))
                self.assertEqual(line.refund(key, units=units), result)
                self.assertEqual(line.refund(('RU', 'order', 'other'), units=units), 409)
            returned = [result for _, result in line.saved.values()]
            self.assertEqual(len(returned), 2)
            self.assertEqual(sum(money for money, _ in returned), 99900)
            self.assertEqual(sum(points for _, points in returned), 1)

    def test_repeat_before_quantity_selection(self):
        line = RefundLine('soup', 50000, 2, 1)
        key = ('RU', 'order', 'first')
        self.assertEqual(line.refund(key), (49900, 1))
        self.assertEqual(line.refund(key), (49900, 1))
        self.assertEqual(line.refund(key, quantity=2), 409)
        self.assertEqual(line.refund(('RU', 'order', 'second')), (50000, 0))
        self.assertEqual(line.refund(('RU', 'order', 'third')), 409)


if __name__ == '__main__':
    unittest.main()
