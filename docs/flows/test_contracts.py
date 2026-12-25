"""Проверка примеров из документов, которые читают разные команды."""
import json
import re
import unittest
from datetime import datetime
from decimal import Decimal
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
    def test_dispatch_budget_includes_both_attempts_and_commit(self):
        logistics = document('domains/logistics.md')
        budget = re.search(r'\*\*([\d, +]+) = ([\d,]+)\s+с\*\*', logistics)
        self.assertIsNotNone(budget)

        def ms(value):
            return Decimal(value.strip().replace(',', '.')) * 1000

        stages = list(map(ms, budget[1].split('+')))
        self.assertEqual(stages, [800, 4000, 4000, 1000])
        self.assertEqual(sum(stages), ms(budget[2]))
        self.assertLess(sum(stages), 10000)
        delay, remaining = re.search(r'заняли ([\d,]+)\s+с, на\s+ответы остаётся ([\d,]+)\s+с',
                                     logistics).groups()
        self.assertEqual(sum(stages) - ms(delay) - stages[-1], ms(remaining))
        self.assertEqual(ms(remaining), 7500)
        for name in ('flows/integration.md', 'architecture/order-walkthrough.md'):
            self.assertIn('logistics.md#срок-назначения-курьера', document(name))

    def test_dispatch_deadline_and_order_timeline(self):
        row, = (r for r in document('operations/slo.md').splitlines()
                if r.startswith('| Назначение |'))
        self.assertIn('DispatchRequested', row)
        op, seconds, unit = row.split('|')[-2].split()
        self.assertEqual((op, seconds, unit), ('<', '10', 'с'))
        deadline_ms = int(seconds) * 1000
        times = [datetime.strptime(r.split('|')[1].strip(), '%H:%M:%S')
                 for r in document('domains/orders.md').splitlines()
                 if r.startswith('| ') and ('`DispatchRequested`' in r or '`AssignmentAccepted`' in r)
                 and re.match(r'\| \d\d:', r)]
        start, notified = times
        self.assertGreater(notified, start)
        self.assertLess((notified - start).total_seconds() * 1000, deadline_ms)
        # Граничные примеры для порога SLO. Срок на попытки может истечь раньше.
        for elapsed, expected in ((9999, True), (10000, False), (10001, False), (None, False)):
            self.assertEqual(elapsed is not None and elapsed < deadline_ms, expected)

    def test_overview_and_containers_route_handoff_via_gateway(self):
        readme = (ROOT / 'README.md').read_text(encoding='utf-8')
        self.assertRegex(readme, r'!\[[^\]]+\]\(docs/architecture/unidraw-overview\.jpg\)')
        logistics = document('domains/logistics.md')
        for page in (readme, document('architecture/c4-container.md'), logistics):
            self.assertRegex(page, r'GW\s+-->\|[^|]*\|\s*Match\b')
        for actor in ('Kitchen', 'Courier'):
            self.assertRegex(logistics, rf'{actor}\[[^\]]+\] -->\|[^|]+\| GW\b')
        self.assertIn('D->>M: POST /v1/offers/{id}/decision', readme)
        self.assertIn('POST /offers/{id}/decision', methods('domains/logistics.md'))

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

    def test_handoff_in_order_timeline_and_diagram(self):
        rows = document('domains/orders.md').splitlines()
        issue, pickup = [line for line in rows if 'POST /v1/assignments/d7/' in line]

        def stamp(value):
            return datetime.strptime(value, '%H:%M:%S')

        start, end = map(stamp, re.findall(r'\d\d:\d\d:\d\d', issue))
        scan = stamp(pickup.split('|')[1].strip())
        self.assertEqual((end - start).total_seconds(), 60)
        self.assertLessEqual(start, scan)
        self.assertLess(scan, end)
        routes = methods('domains/logistics.md')
        readme = (ROOT / 'README.md').read_text(encoding='utf-8')
        diagram = next(block for block in re.findall(r'```mermaid\n(.*?)```', readme, re.S)
                       if block.strip().startswith('sequenceDiagram') and 'PickupConfirmed' in block)
        offset = 0
        for row, action in [(issue, 'handoff-permits'), (pickup, 'pickups')]:
            path = 'POST /v1/assignments/{id}/' + action
            self.assertIn(path.replace('{id}', 'd7'), row)
            self.assertIn(path.replace(' /v1/', ' /'), routes)
            offset = diagram.index(path, offset) + len(path)
        self.assertIn('PickupConfirmed', diagram[offset:])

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
