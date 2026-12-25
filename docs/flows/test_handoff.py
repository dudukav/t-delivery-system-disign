"""Модель выдачи одного заказа. Гонки под блокировкой БД проверяет saga-races.py."""
import unittest


class Handoff:
    def __init__(self):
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
        if (assignment, key) in self.issued:
            return self.issued[assignment, key]
        if not self.ready or self.permit or self.receipt or self.cancel_requested:
            return 409
        # Условные идентификаторы для воспроизводимого примера.
        self.permit = f"ref-{len(self.issued) + 1}", now + 60
        self.issued[assignment, key] = self.permit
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
        if not self.permit or not (kitchen and courier):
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
        self.assertEqual(o.confirm_no_transfer(kitchen=True, courier=False), 409)
        self.assertEqual(o.issue("a", 1, "new", end), 409)
        self.assertEqual(o.confirm_no_transfer(kitchen=True, courier=True), 200)
        new, _ = o.issue("a", 1, "new", end)
        self.assertNotEqual(ref, new)
        self.assertEqual(o.pickup("a", 1, ref, "p", end + 1), 409)
        self.assertEqual(o.pickup("a", 1, new, "p2", end + 1), ("pickup-1", "a", 1))

    def test_reassignment_invalidates_old_code_even_before_expiry(self):
        o = self.order
        old, _ = o.issue("a", 1, "k", 0)
        self.assertEqual(o.assign("b", 2, "second"), 409)
        o.confirm_no_transfer(kitchen=True, courier=True)
        self.assertEqual(o.assign("b", 2, "second"), 200)
        ref, _ = o.issue("b", 2, "k", 10)
        self.assertEqual(o.pickup("a", 1, old, "p", 11), 404)
        self.assertEqual(o.pickup("b", 2, old, "p", 11, "second"), 409)
        self.assertEqual(o.pickup("b", 2, ref, "p", 12, "second"), ("pickup-1", "b", 2))

    def test_cancel_blocks_a_new_permit(self):
        for granted in (False, True):
            o = Handoff()
            o.ready = True
            o.assign("a", 1, "rider")
            if granted:
                o.issue("a", 1, "k", 0)
            o.cancel_requested = True
            if granted:
                self.assertEqual(o.confirm_no_transfer(kitchen=True, courier=True), 200)
            self.assertEqual(o.issue("a", 1, "new", 10), 409)
            self.assertFalse(o.outbox)


if __name__ == "__main__":
    unittest.main()
