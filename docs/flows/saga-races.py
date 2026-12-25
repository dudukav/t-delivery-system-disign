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
    race(f"payment.reserve({c})", f"payment.reserve('x{k}','{first}','capture',1000,'RUB')", 'P1005')
    print('PASS pending capture')
    assert race(f"payment.apply_result({c})", f"payment.apply_result({c})") == ('t', 'f')
    print('PASS duplicate result')
    r = f"'r{k}','{first}','refund',600,'RUB'"
    race(f"payment.reserve({r})", f"payment.reserve('s{k}','{first}','refund',600,'RUB')", 'P1005')
    assert sql(f"SELECT refund_pending FROM payment.balances WHERE order_id='{first}'") == '600'
    assert race(f"payment.apply_result({r})", f"payment.apply_result({r})") == ('t','f')
    assert sql(f"SELECT refunded_minor,refund_pending FROM payment.balances WHERE order_id='{first}'") == '600|0'
    print('PASS refund reservation and duplicate settlement')
    # A fresh order is required: the low-level apply_result test already settled the first.
    other = str(uuid.uuid4())
    sql(f"INSERT INTO payment.balances(order_id,currency,due_minor) VALUES ('{other}','RUB',1000)")
    args = f"'web-{k}','{other}','capture',1000,'RUB'"
    command = f"payment.accept_command('{uuid.uuid4()}',{args})"
    assert race(command, command) == ('t', 'f')
    assert sql(f"SELECT count(*) FROM payment.inbox WHERE operation_id='web-{k}'") == '1'
    assert sql(f"SELECT count(*) FROM payment.operations WHERE order_id='{other}'") == '1'
    print('PASS concurrent command, inbox and reservation')
    event = f"payment.receive_result('RU','bank','{k}',{args},true)"
    assert race(event, event) == ('t', 'f')
    assert sql(f"SELECT count(*) FROM payment.result_outbox WHERE stream_id='{other}'") == '1'
    print('PASS concurrent webhook and result outbox')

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

    for winner, loser, state in [('CANCEL','START','CANCELED'), ('START','CANCEL','CANCELED'),
                                 ('CANCEL','GRANT','CANCELED'), ('GRANT','CANCEL','GRANTED')]:
        oid = uuid.uuid4()
        def dispatch(action):
            return f"matching.decide('{oid}','{action}')"
        if 'GRANT' in (winner, loser):
            sql('SELECT ' + dispatch('START'))
        assert race(dispatch(winner), dispatch(loser))[1] == state
        assert sql('SELECT ' + dispatch('START')) == state
        print('PASS dispatch', winner, loser)
