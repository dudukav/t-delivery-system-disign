"""Verify OpenAPI examples, selected errors, Prometheus, and Grafana expressions."""
from pathlib import Path
from copy import deepcopy
import json
import os
import subprocess as sp
import tempfile
import yaml
from jsonschema import Draft202012Validator, FormatChecker
from openapi_spec_validator import validate

root = Path(__file__).resolve().parents[3]
api=yaml.safe_load((root/'docs/architecture/apis/platform-api.yaml').read_text())
validate(api)
def valid(name, example):
    schema={'$ref':'#/components/schemas/'+name,'components':api['components']}
    return Draft202012Validator(schema,format_checker=FormatChecker()).is_valid(example)

req=api['paths']['/v1/markets/{marketId}/policies/{cityId}']['put']
get=api['paths']['/v1/markets/{marketId}/routing']['get']
def content(branch):
    return branch['content']['application/json']['example']
policy=content(req['requestBody'])
routing=content(get['responses']['200'])
assert valid('Policy',policy) and valid('PolicyResult',content(req['responses']['200']))
assert valid('SignedRouting',routing)
for field,value in [('acceptNewOrders','1'),('maxNewOrdersPerSecond',-1),('untrusted',1)]:
    assert not valid('Policy',{**policy,field:value})
for field,value in [('writerEpoch',0),('policyVersion',0),('endpoint','http://example.invalid'),('cityId','')]:
    bad=deepcopy(routing)
    bad['payload']['routes'][0][field]=value
    assert not valid('SignedRouting',bad)
assert '412' in req['responses']
print('OpenAPI 3.1, 3 valid examples, 7 invalid examples OK',flush=True)

mon=root/'docs/operations/monitoring'
prom=os.environ.get('PROMTOOL','promtool')
def run(*args):
    sp.run([prom,*args],check=True,cwd=mon)
run('check','rules','rules.yml')
suites = ['rules.test.yml', 'catalog.test.yml']
run('test', 'rules', *suites)
rules=[r for g in yaml.safe_load((mon/'rules.yml').read_text())['groups'] for r in g['rules']]
alerts={r['alert'] for r in rules if 'alert' in r}
tests = [test for suite in suites for test in yaml.safe_load((mon/suite).read_text())['tests']]
groups = {g['name']:g for g in yaml.safe_load((mon/'rules.yml').read_text())['groups']}
assert groups['td_catalog']['interval'] == '5s'
covered={a['alertname'] for t in tests for a in t.get('alert_rule_test',[]) if a.get('exp_alerts')}
assert alerts==covered,alerts-covered
panels=json.loads((mon/'city.json').read_text())['panels']
exprs=[tr['expr'].replace('$market','TZ').replace('$city','dar') for panel in panels for tr in panel['targets']]
assert len(panels)==14 and len(exprs)==16 and not any('$' in e for e in exprs)
assert len({p['id'] for p in panels}) == len(panels)
occupied = set()
for panel in panels:
    pos = panel['gridPos']
    for x in range(pos['x'], pos['x']+pos['w']):
        for y in range(pos['y'], pos['y']+pos['h']):
            assert 0 <= x < 24 and y >= 0 and (x,y) not in occupied
            occupied.add((x,y))
    for query in panel['targets']:
        assert 'market="$market"' in query['expr']
        if panel['id'] not in (7,8):
            assert 'city="$city"' in query['expr']
with tempfile.TemporaryDirectory() as tmp:
    name=Path(tmp)/'panels.yml'
    name.write_text(yaml.safe_dump({'groups':[{'name':'panels','rules':[
        {'record':f'td_check_{i}','expr':e} for i,e in enumerate(exprs)]}]}))
    run('check','rules',str(name))
print('rules',len(rules),'alerts with positive tests',len(covered),'datasets',len(tests),
      'Grafana panels',len(panels),'PromQL expressions',len(exprs))
