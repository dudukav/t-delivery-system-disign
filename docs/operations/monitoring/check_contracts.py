"""Verify OpenAPI examples, selected errors, Prometheus, and Grafana expressions."""
from pathlib import Path
from copy import deepcopy
import json
import os
import re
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

# Compare exporter labels with the documented contract. Scrape labels belong to Prometheus.
readme = (mon / 'README.md').read_text()
labels = {metric: set(names.split(',')) for metric, names in
          re.findall(r'`(td_\w+)\{([a-z_,]+)\}`', readme)}
checked = set()

def check_series(series, *, selector=False):
    metric, _, fields = series.partition('{')
    if metric not in labels:
        metric = re.sub(r'_(sum|count)$', '', metric)
    actual = set(re.findall(r'(\w+)="', fields)) - {'job', 'instance'}
    assert metric in labels, metric
    if selector:
        # A dashboard can filter by only a subset of the exporter labels.
        assert actual <= labels[metric], (series, labels[metric])
    else:
        assert actual == labels[metric], (series, labels[metric])
    if actual == labels[metric]:
        checked.add(metric)

for test in tests:
    for row in test.get('input_series', []):
        check_series(row['series'])

# Exercise the two exposition lines verbatim at the last scrape of a 30 s test.
example = re.search(r'```prometheus\n(.*?)\n```', readme, re.S)
assert example, 'Missing catalog example'
samples = []
for line in example[1].splitlines():
    series, value = line.rsplit(' ', 1)
    check_series(series)
    samples.append({'series': series, 'values': '_ _ _ _ _ _ ' + value})
assert len(samples) == 2
catalog_test = {
    'interval': '5s', 'input_series': samples,
    'alert_rule_test': [{'eval_time': '30s', 'alertname': name, 'exp_alerts': []}
                        for name in ('TDCatalogSignalMissing', 'TDStopListLag')],
    'promql_expr_test': [
        {'expr': expr, 'eval_time': '30s',
         'exp_samples': [{'labels': expr + '{market="RU",city="kzn"}', 'value': value}]}
        for expr, value in [('td_city_enabled', 1), ('td:catalog_checkpoint_age:seconds', 5)]
    ],
}
with tempfile.TemporaryDirectory() as tmp:
    example_file = Path(tmp) / 'catalog-example.yml'
    example_file.write_text(yaml.safe_dump({
        'rule_files': [str(mon / 'rules.yml')], 'evaluation_interval': '5s', 'tests': [catalog_test]
    }))
    run('test', 'rules', str(example_file))

groups = {g['name']:g for g in yaml.safe_load((mon/'rules.yml').read_text())['groups']}
assert groups['td_catalog']['interval'] == '5s'
covered={a['alertname'] for t in tests for a in t.get('alert_rule_test',[]) if a.get('exp_alerts')}
assert alerts == covered, alerts ^ covered
# Keep a response and a recovery condition for every alert, including new ones.
documented = set()
for line in readme.splitlines():
    if line.startswith('| `TD'):
        alert_names, response, recovery = line.strip('|').split('|')
        assert response.strip() and recovery.strip(), line
        documented.update(re.findall(r'`(TD\w+)`', alert_names))
assert alerts == documented, alerts ^ documented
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
        for series in re.findall(r'td_\w+\{[^}]+\}', query['expr']):
            check_series(series, selector=True)
assert checked == labels.keys(), labels.keys() - checked
print('README metric contracts', len(checked), 'catalog example OK', flush=True)
with tempfile.TemporaryDirectory() as tmp:
    name=Path(tmp)/'panels.yml'
    name.write_text(yaml.safe_dump({'groups':[{'name':'panels','rules':[
        {'record':f'td_check_{i}','expr':e} for i,e in enumerate(exprs)]}]}))
    run('check','rules',str(name))
print('rules',len(rules),'alerts with positive tests',len(covered),'datasets',len(tests),
      'Grafana panels',len(panels),'PromQL expressions',len(exprs))
