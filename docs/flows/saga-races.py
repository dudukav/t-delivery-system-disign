"""Two independent psql sessions on a fresh disposable PostgreSQL 16 database."""
import subprocess as sp
import time
import uuid

BASE = ['psql', '-XqAt', '-v', 'ON_ERROR_STOP=1', '-v', 'VERBOSITY=verbose']
def sql(q):
    return sp.check_output(BASE + ['-c', q], text=True).strip()

def race(one, two, expected=None):
    # Hold the first transaction until pg_blocking_pids confirms actual overlap.
    a = sp.Popen(BASE, stdin=sp.PIPE, stdout=sp.PIPE, text=True)
    b = None
    try:
        a.stdin.write(f"BEGIN; SELECT pg_backend_pid(); SELECT {one};\n")
        a.stdin.flush()
        pid = int(a.stdout.readline())
        first = a.stdout.readline().strip()
        b = sp.Popen(BASE + ['-c', "SET statement_timeout='12s'; SELECT " + two],
                     stdout=sp.PIPE, stderr=sp.PIPE, text=True)
        for _ in range(100):
            if sql(f"SELECT EXISTS(SELECT FROM pg_stat_activity WHERE {pid} = ANY(pg_blocking_pids(pid)))") == 't':
                break
            time.sleep(.03)
        else:
            raise AssertionError('no observed lock contention')
        a.communicate('COMMIT;\n', timeout=5)
        assert a.returncode == 0
        result, err = b.communicate(timeout=12)
        assert (b.returncode != 0 and expected in err) if expected else b.returncode == 0, err
        return first, result.strip()
    finally:
        for p in (a, b):
            if p and p.poll() is None:
                p.kill()
                p.wait()

if __name__ == '__main__':
    # Use unique keys so the script can be rerun in the same test database.
    k = uuid.uuid4().hex
    q = f"core.checkout('RU','test','{k}','{k}','hash')"
    first, other = race(q, q)
    assert first == other and sql(f"SELECT count(*) FROM core.outbox WHERE stream_id='{first}'") == '1'
    print('PASS checkout')
    race(f"core.advance('{first}',1,'RESTAURANT_PENDING')", f"core.advance('{first}',1,'CANCELED')", 'P1003')
    print('PASS version')
    sql(f"INSERT INTO payment.balances(order_id,currency,due_minor) VALUES ('{first}','RUB',1000)")
    c = f"'{k}','{first}','capture',1000,'RUB'"
    race(f"payment.reserve('RU','bank',{c})", f"payment.reserve('RU','bank','x{k}','{first}','capture',1000,'RUB')", 'P1005')
    print('PASS pending capture')
    assert race(f"payment.apply_result('RU','bank',{c})", f"payment.apply_result('RU','bank',{c})") == ('t', 'f')
    print('PASS duplicate result')
    r = f"'r{k}','{first}','refund',600,'RUB'"
    race(f"payment.reserve('RU','bank',{r})", f"payment.reserve('RU','bank','s{k}','{first}','refund',600,'RUB')", 'P1005')
    assert sql(f"SELECT refund_pending FROM payment.balances WHERE order_id='{first}'") == '600'
    print('PASS refund reservation')
    assert race(f"payment.apply_result('RU','bank',{r})", f"payment.apply_result('RU','bank',{r})") == ('t','f')
    assert sql(f"SELECT refunded_minor,refund_pending FROM payment.balances WHERE order_id='{first}'") == '600|0'
    print('PASS duplicate refund settlement')
    # A fresh order is required: the low-level apply_result test already settled the first.
    other = str(uuid.uuid4())
    sql(f"INSERT INTO payment.balances(order_id,currency,due_minor) VALUES ('{other}','RUB',1000)")
    args = f"'web-{k}','{other}','capture',1000,'RUB'"
    command = f"payment.accept_command('{uuid.uuid4()}','RU','bank',{args})"
    assert race(command, command) == ('t', 'f')
    assert sql(f"SELECT count(*) FROM payment.inbox WHERE operation_id='web-{k}'") == '1'
    assert sql(f"SELECT count(*) FROM payment.operations WHERE order_id='{other}'") == '1'
    print('PASS concurrent command, inbox and reservation')
    event = f"payment.receive_result('RU','bank','{k}',{args},true)"
    assert race(event, event) == ('t', 'f')
    assert sql(f"SELECT count(*) FROM payment.result_outbox WHERE stream_id='{other}'") == '1'
    print('PASS concurrent webhook and result outbox')

    oid, key = uuid.uuid4(), uuid.uuid4().hex
    args = f"'{key}','{oid}','capture',5000,'RUB'"
    sql(f"INSERT INTO payment.balances(order_id,currency,due_minor) VALUES ('{oid}','RUB',5000)")
    race(f"payment.accept_command('{uuid.uuid4()}','RU','bank-A',{args})",
         f"payment.accept_command('{uuid.uuid4()}','RU','bank-B',{args})", 'P1004')
    assert sql(f"SELECT provider FROM payment.operations WHERE operation_id='{key}'") == 'bank-A'
    assert sql(f"SELECT count(*) FROM payment.inbox WHERE operation_id='{key}'") == '1'
    print('PASS concurrent route change rolls back inbox')

    # Two authenticated banks can use the same event id. Only the bound route settles.
    for wrong_first in (True, False):
        oid, key = uuid.uuid4(), uuid.uuid4().hex
        args = f"'{key}','{oid}','capture',5000,'RUB'"
        sql(f"INSERT INTO payment.balances(order_id,currency,due_minor) VALUES ('{oid}','RUB',5000)")
        sql(f"SELECT payment.reserve('RU','bank-A',{args})")
        good = f"payment.receive_result('RU','bank-A','{key}',{args},true)"
        wrong = f"payment.receive_result('RU','bank-B','{key}',{args},false)"
        if wrong_first:
            assert race(wrong, good) == ('f', 't')
        else:
            assert race(good, wrong) == ('t', 'f')
        assert sql(f"SELECT review_reason FROM payment.webhooks WHERE provider_event_id='{key}' "
                   "AND provider='bank-B'") == 'ROUTE_MISMATCH'
        assert sql(f"SELECT captured_minor,capture_pending,result_seq FROM payment.balances "
                   f"WHERE order_id='{oid}'") == '5000|f|1'
        assert sql(f"SELECT count(*) FROM payment.result_outbox WHERE stream_id='{oid}'") == '1'
        print('PASS webhook route, wrong first:', wrong_first)

    for winner in ('ACCEPT', 'DECLINE', 'EXPIRE'):
        key = uuid.uuid4().hex
        oid = sql(f"SELECT core.checkout('RU','u','{key}','{key}','hash')")
        sql(f"SELECT core.advance('{oid}',1,'RESTAURANT_PENDING')")
        delta = '-1 second' if winner == 'EXPIRE' else '2 minutes'
        sql(f"SELECT core.offer_amendment('{oid}',2,115000,75000,clock_timestamp()+interval '{delta}')")
        loser = 'DECLINE' if winner == 'ACCEPT' else 'ACCEPT'
        def resolve(choice):
            return f"core.resolve_amendment('{oid}',3,'{choice}',75000)"
        race(resolve(winner), resolve(loser), 'P1003')
        expected = 'CaptureRequested' if winner == 'ACCEPT' else 'VoidRequested'
        assert sql(f"SELECT payload->>'type' FROM core.outbox WHERE stream_id='{oid}' AND stream_seq>=4") == expected
        print('PASS amendment', winner)

    for timer_first, expired in ((True, True), (False, True), (True, False), (False, False)):
        key = uuid.uuid4().hex
        oid = sql(f"SELECT core.checkout('RU','test','{key}','{key}','hash')")
        sql(f"SELECT core.advance('{oid}',1,'RESTAURANT_PENDING')")
        sql(f"SELECT core.start_capture('{oid}',2,75000,clock_timestamp()+interval '5 minutes')")
        op = sql(f"SELECT operation_id FROM core.capture_waits WHERE order_id='{oid}'")
        if expired:
            sql(f"UPDATE core.capture_waits SET hold_until=clock_timestamp() WHERE order_id='{oid}'")
        timer = f"core.finish_capture('{oid}','{op}','EXPIRE')"
        bank = f"core.finish_capture('{oid}','{op}','CAPTURED',75000)"
        if timer_first:
            race(timer, bank)
        else:
            race(bank, timer)
        expected = 'CANCELED' if expired else 'PREPARING'
        assert sql('SELECT ' + bank) == expected
        events = sql(f"SELECT string_agg(payload->>'type',',' ORDER BY stream_seq) FROM core.outbox "
                     f"WHERE stream_id='{oid}' AND stream_seq>3")
        if expired:
            assert events == ('CaptureReconciliationRequested,' if timer_first else '') + 'RefundRequested'
        else:
            assert events == 'PrepareAllowed,DispatchRequested'
        print('PASS bank and timer, expired:', expired, 'timer first:', timer_first)

    # Two payment attempts reference the same external transaction on one account.
    ref = uuid.uuid4().hex
    results = []
    for suffix in ('a', 'b'):
        oid = uuid.uuid4()
        args = f"'{ref}-{suffix}','{oid}','capture',1000,'RUB'"
        sql(f"INSERT INTO payment.balances(order_id,currency,due_minor) VALUES ('{oid}','RUB',1000)")
        sql(f"SELECT payment.reserve('RU','bank',{args},'shop')")
        results.append(f"payment.receive_result('RU','bank','evt-{ref}-{suffix}',{args},true,'shop','{ref}')")
    assert race(*results) == ('t', 'f')
    assert sql(f"SELECT review_reason FROM payment.webhooks WHERE provider_event_id='evt-{ref}-b'") == 'PROVIDER_REFERENCE_CONFLICT'
    assert sql(f"SELECT capture_pending,captured_minor FROM payment.balances WHERE order_id='{oid}'") == 't|0'
    print('PASS concurrent bank reference reused by another order')

    # Only the winner can choose a local outcome. Once dispatched, ask Matching.
    for cancel_first in (True, False):
        key = uuid.uuid4().hex
        oid = sql(f"SELECT core.checkout('RU','test','{key}','{key}','hash')")
        sql(f"SELECT core.advance('{oid}',1,'RESTAURANT_PENDING')")
        sql(f"SELECT core.start_capture('{oid}',2,75000,clock_timestamp()+interval '5 minutes')")
        op = sql(f"SELECT operation_id FROM core.capture_waits WHERE order_id='{oid}'")
        cancel = f"core.cancel_capture('{oid}',3)"
        bank = f"core.finish_capture('{oid}','{op}','CAPTURED',75000)"
        if cancel_first:
            assert race(cancel, bank) == ('CANCELED', 'CANCELED')
            expected = 'CANCELED|RELEASED|CaptureReconciliationRequested,RefundRequested'
        else:
            assert race(bank, cancel, 'P1003')[0] == 'PREPARING'
            expected = 'PREPARING|USED|PrepareAllowed,DispatchRequested'
        sql('SELECT ' + bank)
        assert sql("SELECT status,hold_state,string_agg(payload->>'type',',' ORDER BY stream_seq) "
                   "FROM core.orders JOIN core.outbox ON stream_id=order_id "
                   f"WHERE order_id='{oid}' AND stream_seq>3 GROUP BY status,hold_state") == expected
        print('PASS customer cancellation and bank, cancel first:', cancel_first)

    for winner, loser, state in [('CANCEL','START','CANCELED'), ('START','CANCEL','CANCELED'),
                                 ('CANCEL','GRANT','CANCELED'), ('GRANT','CANCEL','GRANTED'),
                                 ('CONFIRM','REVOKE','PICKED_UP'), ('REVOKE','CONFIRM','CANCELED'),
                                 ('CONFIRM','CONFIRM','PICKED_UP')]:
        oid = uuid.uuid4()
        ref = uuid.uuid4()
        def dispatch(action):
            arg = f",'{ref}'" if action in ('GRANT', 'CONFIRM', 'REVOKE') else ''
            return f"matching.decide('{oid}','{action}'{arg})"
        if 'START' not in (winner, loser):
            sql('SELECT ' + dispatch('START'))
        if 'CONFIRM' in (winner, loser):
            sql('SELECT ' + dispatch('GRANT'))
            assert sql('SELECT ' + dispatch('CANCEL')) == 'GRANTED'
        first, second = race(dispatch(winner), dispatch(loser))
        assert second == state
        if 'CONFIRM' in (winner, loser):
            assert first == state
            assert sql('SELECT ' + dispatch('CANCEL')) == state
        assert sql('SELECT ' + dispatch('START')) == state
        print('PASS dispatch', winner, loser)

    # A delayed decision can acquire the lock before or after the new grant.
    for stale in ('REVOKE', 'CONFIRM', 'GRANT'):
        for old_first in (True, False):
            oid, old, new = uuid.uuid4(), uuid.uuid4(), uuid.uuid4()
            sql(f"SELECT matching.decide('{oid}','START')")
            sql(f"SELECT matching.decide('{oid}','GRANT','{old}')")
            assert sql(f"SELECT matching.decide('{oid}','REVOKE','{old}')") == 'ASSIGNED'
            delayed = f"matching.decide('{oid}','{stale}','{old}')"
            grant = f"matching.decide('{oid}','GRANT','{new}')"
            if old_first:
                assert race(delayed, grant) == ('ASSIGNED', 'GRANTED')
            else:
                assert race(grant, delayed) == ('GRANTED', 'GRANTED')
            assert sql(f"SELECT active_ref FROM matching.dispatches WHERE order_id='{oid}'") == str(new)
            assert sql(f"SELECT matching.decide('{oid}','CONFIRM','{new}')") == 'PICKED_UP'
            print('PASS replacement and stale', stale, 'old first:', old_first)
