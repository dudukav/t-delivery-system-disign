"""Проверка примеров из документов, которые читают разные команды."""
import json
import re
import unittest
from datetime import datetime
from pathlib import Path
from urllib.parse import unquote

DOCS = Path(__file__).resolve().parents[1]
ROOT = DOCS.parent


def document(name):
    return (DOCS / name).read_text(encoding='utf-8')


def examples(name):
    for kind, block in re.findall(r'```(json|http)\n(.*?)```', document(name), re.S):
        if kind == 'http':
            _, _, block = block.partition('\n\n')
        if block.strip():
            yield json.loads(block)


def example(name, field):
    (result,) = (row for row in examples(name) if field in row)
    return result


def methods(name):
    return {route.replace(' /v1/', ' /') for line in document(name).splitlines()
            if line.startswith('|') for route in re.findall(r'`((?:GET|WSS|POST|PATCH) /[^` ]+)`', line)}


class ProjectExamples(unittest.TestCase):
    def test_public_routes(self):
        # Пути сводной таблицы даны без /v1. Внутреннее API рынка живёт отдельно.
        overview = methods('flows/integration.md')
        public = set()
        for name in ['catalog-requirements', 'order-api', 'logistics']:
            routes = methods(f'domains/{name}.md')
            self.assertTrue(routes, name)
            public.update(routes)
        public.add('POST /payments/webhooks/{market}/{provider}')
        self.assertSetEqual(overview, public)

    def test_quote_order_and_capture(self):
        quote = example('domains/catalog.md', 'goodsMinor')
        request = example('domains/orders.md', 'paymentKind')
        order = example('domains/orders.md', 'orderId')
        bank = example('domains/payments.md', 'providerEventId')
        event = example('flows/order-saga.md', 'eventId')
        amount = quote['goodsMinor'] + quote['deliveryMinor'] + quote['surchargeMinor']
        amount -= quote['discountMinor'] + quote['pointsMinor']
        self.assertEqual(request['quoteId'], quote['quoteId'])
        self.assertEqual(order['orderId'], event['orderId'])
        self.assertEqual((bank['kind'], bank['result']), ('capture', 'SUCCEEDED'))
        self.assertIn("'" + bank['providerOperationId'] + "'", document('flows/checkout-example.sql'))
        self.assertEqual(event['type'], 'PaymentCaptured')
        self.assertEqual(bank['operationId'], event['payload']['operationId'])
        self.assertEqual(event['payload']['purpose'], 'ORDER')
        for row in (quote, order, bank, event['payload']):
            self.assertEqual((row['amountMinor'], row['currency']), (amount, 'RUB'))
        self.assertEqual(amount, 115000)

    def test_menu_and_stop_list(self):
        menu = example('domains/catalog.md', 'validUntil')
        changes = example('domains/catalog.md', 'eventId')
        rejected = example('domains/catalog.md', 'changedItems')
        quote_request = example('domains/catalog.md', 'addressVersion')
        stamp = lambda key: datetime.fromisoformat(menu[key].replace('Z', '+00:00'))
        self.assertEqual((stamp('validUntil') - stamp('freshAsOf')).total_seconds(), 25)
        self.assertEqual(quote_request['menuVersion'], menu['menuVersion'])
        self.assertEqual(changes['restaurantId'], menu['restaurantId'])
        self.assertEqual(changes['menuVersion'], menu['menuVersion'] + 1)
        self.assertEqual(rejected['menuVersion'], changes['menuVersion'])
        self.assertEqual(rejected['code'], 'MENU_CHANGED')
        stopped = {i['itemId'] for i in changes['payload']['items'] if not i['available']}
        self.assertTrue(stopped & {i['itemId'] for i in quote_request['items']})
        self.assertEqual({i['itemId'] for i in rejected['changedItems']}, stopped)

    def test_refund_balance_in_support_view(self):
        view = example('domains/payments.md', 'operations')
        def total(kind, state):
            return sum(o['amountMinor'] for o in view['operations']
                       if o['kind'] == kind and o['state'] == state)
        self.assertEqual(view['capturedMinor'], total('capture', 'SUCCEEDED'))
        self.assertEqual(view['refundedMinor'], total('refund', 'SUCCEEDED'))
        self.assertEqual(view['refundPending'], total('refund', 'PENDING'))
        self.assertEqual(view['availableForRefundMinor'],
                         view['capturedMinor'] - view['refundedMinor'] - view['refundPending'])
        self.assertGreaterEqual(view['availableForRefundMinor'], 0)

    def test_missing_soup_refund(self):
        quote = example('domains/catalog.md', 'goodsMinor')
        price = example('domains/catalog.md', 'eventId')['payload']['items'][0]['priceMinor']
        refund = example('domains/payments.md', 'caseId')

        # В корзине две строки. Остаток получает строка с большей дробной долей.
        # При равенстве выигрывает l1, суп стоит в l2.
        def share(total, part, base):
            units, rem = divmod(total * part, base)
            return units + (rem * 2 > base)

        discount = share(quote['discountMinor'], price, quote['goodsMinor'])
        points = share(quote['points'], price - discount, quote['goodsMinor'] - quote['discountMinor'])
        point_cost, rem = divmod(quote['pointsMinor'], quote['points'])
        self.assertEqual((discount, points, point_cost, rem), (4167, 21, 100, 0))
        self.assertEqual(refund['reason'], 'MISSING_ITEM')
        self.assertEqual(refund['currency'], quote['currency'])
        self.assertEqual(refund['amountMinor'], price - discount - points * point_cost)

    def test_payment_reconciliation_intervals(self):
        schedule = r'\b(\d+),\s*(\d+),\s*(\d+)\s+и\s+(\d+)\s+с\b'
        for name in ['domains/payment-operations.md', 'domains/payments.md',
                     'operations/reliability.md', 'architecture/order-walkthrough.md']:
            with self.subTest(name=name):
                self.assertEqual(set(re.findall(schedule, document(name))), {('5', '15', '60', '180')})

    def test_internal_links(self):
        for page in [ROOT / 'README.md', *DOCS.rglob('*.md')]:
            body = re.sub(r'```.*?```', '', page.read_text(encoding='utf-8'), flags=re.S)
            for link in re.findall(r'\]\(([^)]+)\)', body):
                if link.startswith(('https://', 'http://', 'mailto:')):
                    continue
                file, _, anchor = unquote(link).partition('#')
                target = (page.parent / file).resolve() if file else page
                with self.subTest(page=page.name, link=link):
                    self.assertTrue(target.is_relative_to(ROOT) and target.exists(), link)
                    if anchor and target.suffix == '.md':
                        headings = re.findall(r'^#+\s+(.+)$', target.read_text(encoding='utf-8'), re.M)
                        slugs = {re.sub(r'[^\w\s-]', '', h.lower()).replace(' ',' ').replace(' ','-')
                                 for h in headings}
                        self.assertIn(anchor, slugs)


if __name__ == '__main__':
    unittest.main()
