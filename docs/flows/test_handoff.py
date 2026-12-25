"""Модель выдачи одного заказа. Гонки под блокировкой БД проверяет saga-races.py."""
import unittest
from typing import NamedTuple


class Permit(NamedTuple):
    market: str
    assignment: str
    generation: int
    ref: str


class Handoff:
    def __init__(self, market="RU"):
        self.market = market
        self.ready = False
        self.assignment = None
        self.permit = None
        self.cancel_requested = False
        self.receipt = None
        self.issued = {}
        self.outbox = []

    def assign(self, assignment, generation, courier):
        if self.permit or self.receipt or self.cancel_requested:
            return 409
        if self.assignment and generation <= self.assignment[1]:
            return 409
        self.assignment = assignment, generation, courier
        return 200

    def issue(self, assignment, generation, key, now, restaurant="kitchen"):
        if restaurant != "kitchen":
            return 404
        if not self.assignment or (assignment, generation) != self.assignment[:2]:
            return 409
        request = self.market, assignment, generation, restaurant, key
        if request in self.issued:
            return self.issued[request]
        if not self.ready or self.permit or self.receipt or self.cancel_requested:
            return 409
        # Условные идентификаторы для воспроизводимого примера.
        self.permit = f"ref-{len(self.issued) + 1}", now + 60
        self.issued[request] = self.permit
        return self.permit

    def pickup(self, assignment, generation, ref, key, now, courier="rider"):
        if not self.assignment or courier != self.assignment[2]:
            return 404
        request = assignment, generation, ref, key
        if self.receipt:
            return self.receipt[1] if request == self.receipt[0] else 409
        if ((assignment, generation) != self.assignment[:2] or not self.permit
                or ref != self.permit[0] or now >= self.permit[1]):
            return 409
        self.receipt = request, ("pickup-1", assignment, generation)
        self.permit = None
        self.outbox.append(("PickupConfirmed", self.receipt[1]))
        return self.receipt[1]

    def confirm_no_transfer(self, *, kitchen, courier):
        """Оба участника уже прошли проверку прав. Сверяем их ответы под блокировкой."""
        if not self.permit:
            return 409
        current = Permit(self.market, *self.assignment[:2], self.permit[0])
        if kitchen != current or courier != current:
            return 409
        self.permit = None
        return 200


class HandoffTests(unittest.TestCase):
    def setUp(self):
        self.order = Handoff()
        self.order.assign("a", 1, "rider")
        self.order.ready = True

    def test_ready_and_assignment_in_either_order(self):
        for ready_first in (True, False):
            order = Handoff()
            order.ready = ready_first
            if not ready_first:
                order.assign("a", 1, "rider")
            self.assertEqual(order.issue("a", 1, "key", 10), 409)
            if ready_first:
                order.assign("a", 1, "rider")
            order.ready = True
            self.assertEqual(order.issue("a", 1, "key", 15), ("ref-1", 75))

    def test_wrong_actor_or_generation(self):
        o = self.order
        self.assertEqual(o.issue("a", 1, "k", 0, restaurant="other"), 404)
        ref, _ = o.issue("a", 1, "k", 0)
        self.assertEqual(o.issue("a", 2, "k", 0), 409)
        self.assertEqual(o.pickup("a", 1, ref, "p", 1, courier="other"), 404)
        self.assertEqual(o.pickup("a", 2, ref, "p", 1), 409)
        self.assertFalse(o.outbox)

    def test_replays_do_not_extend_expiry_or_repeat_pickup(self):
        o = self.order
        ref, end = o.issue("a", 1, "k", 10)
        self.assertEqual(o.issue("a", 1, "k", 69), (ref, 70))
        self.assertEqual(o.issue("a", 1, "new", 69), 409)
        receipt = o.pickup("a", 1, ref, "p", end - 1)
        self.assertEqual(receipt, ("pickup-1", "a", 1))
        self.assertEqual(o.pickup("a", 1, ref, "p", end + 1), receipt)
        self.assertEqual(o.pickup("a", 1, ref, "p", end, courier="other"), 404)
        self.assertEqual(o.pickup("a", 1, "changed", "p", end), 409)
        self.assertEqual(o.pickup("a", 1, ref, "new", end), 409)
        self.assertEqual(o.outbox, [("PickupConfirmed", receipt)])

    def test_expiry_needs_reconciliation_before_reissue(self):
        o = self.order
        ref, end = o.issue("a", 1, "k", 0)
        self.assertEqual(o.pickup("a", 1, ref, "p", end), 409)
        permit = Permit("RU", "a", 1, ref)
        self.assertEqual(o.confirm_no_transfer(kitchen=permit, courier=None), 409)
        self.assertEqual(o.issue("a", 1, "new", end), 409)
        self.assertEqual(o.confirm_no_transfer(kitchen=permit, courier=permit), 200)
        new, _ = o.issue("a", 1, "new", end)
        self.assertNotEqual(ref, new)
        self.assertEqual(o.pickup("a", 1, ref, "p", end + 1), 409)
        self.assertEqual(o.pickup("a", 1, new, "p2", end + 1), ("pickup-1", "a", 1))

    def test_reassignment_invalidates_old_code_even_before_expiry(self):
        o = self.order
        old, _ = o.issue("a", 1, "k", 0)
        self.assertEqual(o.assign("b", 2, "second"), 409)
        permit = Permit("RU", "a", 1, old)
        self.assertEqual(o.confirm_no_transfer(kitchen=permit, courier=permit), 200)
        self.assertEqual(o.assign("b", 2, "second"), 200)
        ref, _ = o.issue("b", 2, "k", 10)
        self.assertEqual(o.confirm_no_transfer(kitchen=permit, courier=permit), 409)
        self.assertEqual(o.pickup("a", 1, old, "p", 11), 404)
        self.assertEqual(o.pickup("b", 2, old, "p", 11, "second"), 409)
        self.assertEqual(o.pickup("b", 2, ref, "p", 12, "second"), ("pickup-1", "b", 2))

    def test_cancel_blocks_a_new_permit(self):
        for granted in (False, True):
            o = Handoff()
            o.ready = True
            o.assign("a", 1, "rider")
            if granted:
                ref, _ = o.issue("a", 1, "k", 0)
                permit = Permit("RU", "a", 1, ref)
            o.cancel_requested = True
            if granted:
                self.assertEqual(o.confirm_no_transfer(kitchen=permit, courier=permit), 200)
            self.assertEqual(o.issue("a", 1, "new", 10), 409)
            self.assertFalse(o.outbox)

    def test_delayed_reconciliation_cannot_revoke_replacement(self):
        for when in (10, 61):
            with self.subTest(reissued_at=when):
                o = Handoff()
                o.ready = True
                o.assign("a", 1, "rider")
                old, end = o.issue("a", 1, "k1", 0)
                first = Permit("RU", "a", 1, old)
                self.assertEqual(o.confirm_no_transfer(kitchen=first, courier=first), 200)
                self.assertEqual(o.confirm_no_transfer(kitchen=first, courier=first), 409)
                new, _ = o.issue("a", 1, "k2", when)
                second = Permit("RU", "a", 1, new)
                self.assertNotEqual(first, second)
                self.assertEqual(o.issue("a", 1, "k1", when), (old, end))
                for a, b in ((first, first), (first, second), (second, first)):
                    self.assertEqual(o.confirm_no_transfer(kitchen=a, courier=b), 409)
                self.assertEqual(o.pickup("a", 1, old, "p1", when), 409)
                receipt = o.pickup("a", 1, new, "p2", when + 1)
                self.assertEqual(receipt, ("pickup-1", "a", 1))
                self.assertEqual(o.confirm_no_transfer(kitchen=second, courier=second), 409)
                self.assertEqual(o.outbox, [("PickupConfirmed", receipt)])

    def test_each_participant_must_confirm_the_current_permit(self):
        o = self.order
        ref, _ = o.issue("a", 1, "k", 0)
        current = Permit("RU", "a", 1, ref)
        for bad in (None, current._replace(market="KZ"), current._replace(assignment="b"),
                    current._replace(generation=2), current._replace(ref="unknown")):
            for a, b in ((bad, bad), (bad, current), (current, bad)):
                self.assertEqual(o.confirm_no_transfer(kitchen=a, courier=b), 409)
        self.assertEqual(o.confirm_no_transfer(kitchen=current, courier=current), 200)

    def test_cancel_pending_does_not_erase_a_valid_pickup(self):
        o = self.order
        ref, _ = o.issue("a", 1, "k", 0)
        o.cancel_requested = True
        receipt = o.pickup("a", 1, ref, "p", 59)
        self.assertEqual(receipt, ("pickup-1", "a", 1))
        self.assertEqual(o.pickup("a", 1, ref, "p", 61), receipt)
        self.assertEqual(o.outbox, [("PickupConfirmed", receipt)])


if __name__ == "__main__":
    unittest.main()
