"""Real RBS resolution, ownership, union evidence and boundary regressions."""
from copy import deepcopy
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

HERE = Path(__file__).resolve().parents[1]
REPO = HERE.parents[1]
sys.path.insert(0, str(HERE / 'tools'))
from build_diagram import fingerprint, make_source
from rbs_dependencies import extract
spec = importlib.util.spec_from_file_location('refresh_diagram', HERE / 'refresh_diagram.py')
refresh = importlib.util.module_from_spec(spec)
spec.loader.exec_module(refresh)
S = '{http://www.w3.org/2000/svg}'


class ParserTests(unittest.TestCase):
    def parse(self, signature, private=None):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'sig').mkdir()
            (root / 'sig/example.rbs').write_text(signature)
            if private:
                (root / 'sig/_private').mkdir()
                (root / 'sig/_private/internal.rbs').write_text(private)
            return subprocess.run(['bundle', 'exec', 'ruby', str(HERE / 'tools/extract_rbs.rb'), str(root)],
                                  cwd=REPO, text=True, capture_output=True)

    def test_official_resolution_covers_nested_types_aliases_mixins_and_private_files(self):
        result = self.parse('''module Phronomy
  class Parent
  end
  interface _Contract
    def call: () -> Parent
  end
  module Mixin : _Contract
  end
  type value = Parent | nil
  class Client[A < Parent] < Parent
    include Mixin
    @value: value
    attr_accessor target: _Contract
    def run: [B < Parent] (Array[value], *Parent, keyword: { item: Parent? }, **_Contract) { (singleton(Parent)) -> B } -> ^(Parent) -> Parent
  end
  class Alias = Parent
  module AliasMixin = Mixin
end
''', 'module Phronomy\n  class Internal\n    def call: () -> Parent\n  end\nend\n')
        self.assertEqual(0, result.returncode, result.stderr)
        parsed = json.loads(result.stdout)
        refs = parsed['references']
        self.assertIn('sig/_private/internal.rbs', parsed['files'])
        self.assertEqual({'Phronomy::Parent', 'Phronomy::_Contract', 'Phronomy::Mixin', 'Phronomy::value', 'Array'}, {r['name'] for r in refs})
        self.assertTrue({'type', 'inheritance', 'mixin', 'self_type', 'alias'} <= {r['category'] for r in refs})
        self.assertTrue(all(r['line'] > 0 and r['text'] for r in refs))
        self.assertIn('Phronomy::Internal', {r['owner'] for r in refs})

    def test_unknown_types_and_invalid_syntax_fail_instead_of_dropping_edges(self):
        for signature in ['module Phronomy\n class Client\n def run: () -> Missing\n end\nend\n',
                          'module Phronomy\n invalid @@@\nend\n']:
            with self.subTest(signature=signature):
                result = self.parse(signature)
                self.assertNotEqual(0, result.returncode)
                self.assertTrue(result.stderr)


class ProjectTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.work = tempfile.TemporaryDirectory()
        subprocess.run([sys.executable, str(HERE / 'tools/analyze_dependencies.py'), str(REPO), cls.work.name],
                       check=True, stdout=subprocess.DEVNULL)
        cls.audit = json.loads((Path(cls.work.name) / 'module_audit_scoped.json').read_text())
        cls.ruby = json.loads((Path(cls.work.name) / 'module_audit_ruby_scoped.json').read_text())

    @classmethod
    def tearDownClass(cls):
        cls.work.cleanup()

    def test_all_four_clients_reference_contracts_and_services_without_contract_reverse_edges(self):
        pairs = {(p['from'], p['to']): p for p in self.audit['module_pairs']}
        for feature in ['llm_adapter', 'vector_store', 'embeddings', 'storage']:
            base = 'lib/phronomy/' + feature
            with self.subTest(feature=feature):
                pair = pairs[base + '/async', base]
                self.assertTrue(pair['rbs_references'])
                self.assertIn((base + '/async', 'lib/phronomy/execution'), set(pairs))
                self.assertNotIn((base + '/async', 'lib/phronomy/engine'), set(pairs))
                self.assertNotIn((base, base + '/async'), pairs)
                self.assertNotIn((base, 'lib/phronomy/engine'), pairs)
        self.assertEqual(len(pairs), len(self.audit['module_pairs']))
        ruby_pairs = {(p['from'], p['to']) for p in self.ruby['module_pairs']}
        self.assertEqual(ruby_pairs, {key for key, pair in pairs.items() if pair['references'] or pair['requires']})
        self.assertEqual(len(list(REPO.glob('sig/**/*.rbs'))), self.audit['summary']['rbs_files'])

    def test_ownership_follows_declarations_not_legacy_signature_file_directory(self):
        refs = self.audit['rbs']['references']
        client = next(r for r in refs if r['owner'] == 'Phronomy::LLMAdapter::AsyncClient' and r['name'] == 'Phronomy::LLMAdapter::Base')
        self.assertEqual('lib/phronomy/llm_adapter/async', client['from'])
        self.assertEqual('sig/_private/phronomy/llm_adapter/async/async_client.rbs', client['file'])
        aliases = [r for r in refs if r['name'] == 'Phronomy::Storage::resource_ref']
        self.assertTrue(aliases)
        self.assertTrue(all(r['to'] == 'lib/phronomy/storage' for r in aliases))
        configuration = next(r for r in refs if r['owner'] == 'Phronomy' and r['member'] == 'configuration')
        self.assertEqual('lib/phronomy/runtime_composition', configuration['from'])
        self.assertEqual('lib/phronomy/runtime_composition/global_configuration.rb', configuration['source_definition']['file'])
        # Namespace-only reopenings must not take ownership of Persistence's API.
        repository = next(r for r in refs if r['owner'] == 'Phronomy::Persistence' and r['member'] == 'backend')
        self.assertEqual('lib/phronomy/persistence', repository['from'])
        self.assertEqual('lib/phronomy/persistence/persistence.rb', repository['source_definition']['file'])
        identity = self.audit['rbs']['ownership']['Phronomy::Persistence']
        self.assertEqual('lib/phronomy/persistence/persistence.rb', identity['file'])

    def test_complete_type_graph_passes_without_a_baseline_and_rejects_reverse_references(self):
        result = refresh.check_boundaries(self.audit, 'storage', REPO)
        self.assertTrue(result['passed'], result)
        self.assertEqual([], result['violations'])
        self.assertFalse((HERE / 'config/rbs_boundary_baseline.json').exists())
        for target in ['lib/phronomy/context', 'lib/phronomy/llm_adapter',
                       'lib/phronomy/runtime_composition']:
            changed = deepcopy(self.audit)
            changed['module_pairs'].append({'from': 'lib/phronomy/configuration', 'to': target,
                                           'references': [], 'requires': [],
                                           'rbs_references': [{'origin': 'rbs'}]})
            with self.subTest(target=target):
                self.assertFalse(refresh.check_boundaries(changed, 'storage', REPO)['passed'])

    def test_stopped_recovery_contract_is_independent_of_its_runtime_composition(self):
        recovery = 'lib/phronomy/recovery'
        composition = 'lib/phronomy/runtime_composition'
        pairs = {(p['from'], p['to']) for p in self.audit['module_pairs']}
        self.assertIn((composition, recovery), pairs)
        for source, target in ((recovery, composition), ('lib/phronomy/execution', recovery),
                               ('lib/phronomy/engine', recovery)):
            changed = deepcopy(self.audit)
            changed['module_pairs'].append({'from': source, 'to': target, 'references': [], 'requires': [],
                                           'rbs_references': [{'origin': 'rbs'}]})
            with self.subTest(source=source, target=target):
                self.assertFalse(refresh.check_boundaries(changed, 'storage', REPO)['passed'])

    def test_runtime_errors_are_independent_of_engine_and_unreachable_from_execution(self):
        errors = 'lib/phronomy/runtime_errors'
        engine = 'lib/phronomy/engine'
        execution = 'lib/phronomy/execution'
        pairs = {(p['from'], p['to']) for p in self.audit['module_pairs']}
        self.assertIn((engine, errors), pairs)
        self.assertEqual({'lib/phronomy/common'}, {b for a, b in pairs if a == errors})
        for source, target in ((errors, engine), (errors, execution), (execution, errors),
                               (execution + '/concurrency', errors)):
            changed = deepcopy(self.audit)
            changed['module_pairs'].append({'from': source, 'to': target, 'references': [], 'requires': [],
                                           'rbs_references': [{'origin': 'rbs'}]})
            with self.subTest(source=source, target=target):
                violations = refresh.check_boundaries(changed, 'storage', REPO)['violations']
                self.assertIn([source, target], [v.get('path') for v in violations])

    def test_execution_notifications_cannot_reach_runtime_settings(self):
        settings = 'lib/phronomy/configuration'
        for source in ('lib/phronomy/execution', 'lib/phronomy/execution/concurrency'):
            with self.subTest(source=source):
                self.assertNotIn(settings, {p['to'] for p in self.audit['module_pairs'] if p['from'] == source})
                changed = deepcopy(self.audit)
                changed['module_pairs'].append({'from': source, 'to': settings, 'references': [],
                                                'requires': [], 'rbs_references': [{'origin': 'rbs'}]})
                violations = refresh.check_boundaries(changed, 'storage', REPO)['violations']
                self.assertIn([source, settings], [v.get('path') for v in violations])

    def test_invocation_entry_points_own_the_concrete_context_in_ruby_and_rbs(self):
        api = 'lib/phronomy/invocation'
        execution = 'lib/phronomy/execution'
        refs = self.audit['rbs']['references']
        contexts = [r for r in refs if r['name'] == 'Phronomy::InvocationContext']
        self.assertEqual({'run', 'run_async', 'compose', 'compose_async', 'context', 'start_child'},
                         {r['member'] for r in contexts if r['owner'] == 'Phronomy::Invocation'})
        self.assertEqual({(api, api)}, {(r['from'], r['to']) for r in contexts})
        self.assertEqual(execution, self.audit['rbs']['ownership']['Phronomy::Execution']['directory'])
        pairs = {(p['from'], p['to']): p for p in self.audit['module_pairs']}
        callers = pairs['lib/phronomy/multi_agent', api]['references']
        self.assertTrue(any(r['receiver_method'] == 'compose_async' for r in callers))
        self.assertIn((api, execution), pairs)
        self.assertNotIn((execution, api), pairs)

    def test_invocation_and_action_errors_reject_reverse_dependencies_even_in_types(self):
        execution = 'lib/phronomy/execution'
        engine = 'lib/phronomy/engine'
        api = 'lib/phronomy/invocation'
        errors = 'lib/phronomy/action_errors'
        pairs = {(p['from'], p['to']) for p in self.audit['module_pairs']}
        self.assertEqual({'lib/phronomy/common'}, {b for a, b in pairs if a == errors})
        for source in (engine, 'lib/phronomy/agent/execution', 'lib/phronomy/workflow/execution'):
            self.assertIn((source, errors), pairs)
        for source, target in ((execution, api), (execution, errors), (engine, api),
                               (api, engine), (errors, execution), (errors, 'lib/phronomy/workflow/execution')):
            with self.subTest(source=source, target=target):
                changed = deepcopy(self.audit)
                changed['module_pairs'].append({'from': source, 'to': target, 'references': [],
                                                'requires': [], 'rbs_references': [{'origin': 'rbs'}]})
                result = refresh.check_boundaries(changed, 'storage', REPO)
                self.assertIn([source, target], [v.get('path') for v in result['violations']])

    def test_persistence_contracts_and_domain_consumers_reject_raw_storage_coupling(self):
        pairs = {(p['from'], p['to']) for p in self.audit['module_pairs']}
        contract = 'lib/phronomy/persistence'
        self.assertEqual({'lib/phronomy/common', 'lib/phronomy/storage', 'lib/phronomy/content_store'}, {t for s, t in pairs if s == contract})
        for name in ('agent', 'agent/execution', 'agent/lifecycle', 'agent/recovery',
                     'agent/recovery/recovery_coordinator', 'multi_agent', 'workflow/execution',
                     'agent/persistence', 'multi_agent/persistence', 'workflow/persistence'):
            self.assertIn(('lib/phronomy/' + name, contract), pairs)
        self.assertNotIn(('lib/phronomy/agent/handoff', contract), pairs)
        domains = {'lib/phronomy/agent', 'lib/phronomy/multi_agent', 'lib/phronomy/workflow'}
        modules = {m['directory'] for m in self.audit['modules']}
        consumers = {m for m in modules if any(m == d or m.startswith(d + '/') for d in domains)}
        storage = {m for m in modules if m == 'lib/phronomy/storage' or m.startswith('lib/phronomy/storage/')}
        forbidden = {(source, target) for source in consumers for target in storage}
        self.assertFalse(pairs & forbidden)
        changed = deepcopy(self.audit)
        for source, target in sorted(forbidden):
            changed['module_pairs'].append({'from': source, 'to': target, 'references': [],
                                           'requires': [], 'rbs_references': [{'origin': 'rbs'}]})
        violations = refresh.check_boundaries(changed, 'storage', REPO)['violations']
        self.assertEqual(forbidden, {tuple(v['pair']) for v in violations
                                     if v['kind'] == 'domain-consumer-reaches-raw-storage'})
        for source, target in [(contract, 'lib/phronomy/agent'),
                               (contract, 'lib/phronomy/persistence_composition'),
                               (contract, 'lib/phronomy/workflow/persistence'),
                               ('lib/phronomy/storage', contract),
                               ('lib/phronomy/storage/backends', contract)]:
            changed = deepcopy(self.audit)
            changed['module_pairs'].append({'from': source, 'to': target})
            self.assertFalse(refresh.check_boundaries(changed, 'storage', REPO)['passed'])

    def test_svg_keeps_rbs_evidence_and_marks_type_only_matrix_cells(self):
        svg = make_source(self.audit, refresh.read_architecture('storage'), 'TEST_TREE', 'rbs-test', candidate=True)
        root = ET.fromstring(svg)
        meta = json.loads(root.find(S + 'metadata').text)
        edge = next(e for e in meta['edges'] if (e['from'], e['to']) == ('M66', 'M15'))
        pair = next(p for p in self.audit['module_pairs'] if (p['from'], p['to']) == ('lib/phronomy/llm_adapter/async', 'lib/phronomy/llm_adapter'))
        self.assertEqual(len(pair['rbs_references']), edge['t'])
        self.assertEqual(0, edge['c'] + edge['l'])
        self.assertEqual('rbs', edge['evidence'][0]['origin'])
        matrix = next(n for n in root.iter() if n.get('id') == 'matrix_M66_M15')
        self.assertEqual(['T'], [n.text for n in matrix.iter(S + 'text')])
        self.assertIn('sig/_private/phronomy/llm_adapter/async/async_client.rbs', next(matrix.iter(S + 'title')).text)

    def test_content_service_uses_storage_without_reverse_or_concrete_dependencies(self):
        config = refresh.read_architecture('storage')
        kinds = {g['id']: g['kind'] for g in config['groups']}
        content = 'lib/phronomy/content_store'
        storage = 'lib/phronomy/storage'
        module = next(m for m in config['modules'] if m['directory'] == content)
        self.assertEqual('content_service', kinds[module['group']])
        self.assertIn((content, storage), {(p['from'], p['to']) for p in self.audit['module_pairs']})
        self.assertTrue(refresh.check_boundaries(self.audit, 'storage', REPO)['passed'])
        for source, target in [(storage, content), (storage + '/backends', content),
                               ('lib/phronomy/engine', content),
                               ('lib/phronomy/llm_adapter', content),
                               (content, storage + '/backends'), (content, storage + '/async'),
                               (content, 'lib/phronomy/engine'),
                               (content, 'lib/phronomy/persistence')]:
            with self.subTest(source=source, target=target):
                changed = deepcopy(self.audit)
                changed['module_pairs'].append({'from': source, 'to': target,
                                               'references': [], 'requires': [],
                                               'rbs_references': [{'origin': 'rbs'}]})
                self.assertFalse(refresh.check_boundaries(changed, 'storage', REPO)['passed'])
        changed = deepcopy(self.audit)
        changed['module_pairs'].append({'from': 'lib/phronomy/common', 'to': 'lib/phronomy/engine'})
        result = refresh.check_boundaries(changed, 'storage', REPO)
        self.assertTrue(any(v['kind'] == 'content-service-reaches-unrelated-responsibility'
                            for v in result['violations']))

    def test_vector_contracts_and_document_helpers_have_no_hidden_domain_path(self):
        self.assertTrue(refresh.check_boundaries(self.audit, 'storage', REPO)['passed'])
        for source, target in [('vector_store', 'embeddings'), ('embeddings', 'vector_store'),
                               ('vector_store', 'storage'), ('embeddings', 'llm_adapter'),
                               ('documents/loader', 'vector_store'), ('documents/splitter', 'agent')]:
            with self.subTest(source=source, target=target):
                changed = deepcopy(self.audit)
                changed['module_pairs'].append({'from': 'lib/phronomy/' + source,
                                               'to': 'lib/phronomy/' + target,
                                               'references': [], 'requires': [],
                                               'rbs_references': [{'origin': 'rbs'}]})
                self.assertFalse(refresh.check_boundaries(changed, 'storage', REPO)['passed'])

    def test_source_fingerprint_covers_private_and_public_signatures(self):
        hashes = fingerprint(REPO)
        self.assertEqual({str(p.relative_to(REPO)) for p in REPO.glob('sig/**/*.rbs')}, {p for p in hashes if p.startswith('sig/')})

    def test_execution_contracts_follow_ruby_owners_and_reject_indirect_implementation_dependencies(self):
        contract = 'lib/phronomy/execution'
        token = contract + '/concurrency'
        pairs = {(p['from'], p['to']) for p in self.audit['module_pairs']}
        # Synchronous formatters no longer mix in a generic invocation interface.
        for source in ['lib/phronomy/context', 'lib/phronomy/output_parser']:
            self.assertNotIn((source, contract), pairs)
            self.assertNotIn((source, 'lib/phronomy/engine'), pairs)
        for source in ['lib/phronomy/tool', 'lib/phronomy/storage/async',
                       'lib/phronomy/vector_store/async', 'lib/phronomy/embeddings/async']:
            self.assertIn((source, token), pairs)
            self.assertIn((source, 'lib/phronomy/execution'), pairs)
            self.assertNotIn((source, 'lib/phronomy/engine/concurrency'), pairs)
        for source, target in [(contract, 'lib/phronomy/engine'), (token, 'lib/phronomy/engine'),
                               ('lib/phronomy/common', 'lib/phronomy/engine'),
                               (contract, 'lib/phronomy/agent'),
                               ('lib/phronomy/storage', contract),
                               ('lib/phronomy/storage/backends', contract),
                               ('lib/phronomy/configuration', contract)]:
            with self.subTest(source=source, target=target):
                changed = deepcopy(self.audit)
                changed['module_pairs'].append({'from': source, 'to': target,
                                               'references': [], 'requires': [],
                                               'rbs_references': [{'origin': 'rbs'}]})
                self.assertFalse(refresh.check_boundaries(changed, 'storage', REPO)['passed'])
        rbs = self.audit['rbs']['references']
        result = next(r for r in rbs if r['owner'] == 'Phronomy::Storage::AsyncClient'
                      and r['name'] == 'Phronomy::AsyncResult')
        self.assertEqual('lib/phronomy/execution', result['to'])
        cancellation = next(r for r in rbs if r['owner'] == 'Phronomy::Storage::AsyncClient'
                            and r['name'] == 'Phronomy::Concurrency::CancellationToken')
        self.assertEqual(token, cancellation['to'])

    def test_revision_label_does_not_disable_synchronous_backend_boundary(self):
        changed = deepcopy(self.audit)
        changed['module_pairs'].append({'from': 'lib/phronomy/storage/backends',
                                       'to': 'lib/phronomy/execution'})
        architecture = refresh.read_architecture('storage')
        architecture['annotation_source_revision'] = 'future-display-label'
        self.assertFalse(refresh.check_boundaries(changed, 'storage', REPO, architecture)['passed'])

    def test_neutral_results_and_worker_mechanisms_reject_upward_paths(self):
        self.assertTrue(refresh.check_boundaries(self.audit, 'storage', REPO)['passed'])
        prefix = 'lib/phronomy/'
        for source, target in [
            ('execution', 'engine'),
            ('execution', 'tracing'),
            ('execution/concurrency', 'engine'),
            ('execution/concurrency', 'tracing'),
            ('engine/concurrency', 'engine'),
            ('common', 'execution'),
            ('context', 'agent'),
            ('context', 'engine'),
            ('tool', 'agent'),
            ('tool', 'engine'),
        ]:
            with self.subTest(source=source, target=target):
                changed = deepcopy(self.audit)
                changed['module_pairs'].append({'from': prefix + source, 'to': prefix + target})
                self.assertFalse(refresh.check_boundaries(changed, 'storage', REPO)['passed'])

    def test_workflow_checks_every_ruby_and_rbs_use_on_the_measured_engine_edge(self):
        edge = next(p for p in self.audit['module_pairs'] if
                    p['from'] == 'lib/phronomy/workflow/execution' and p['to'] == 'lib/phronomy/engine')
        self.assertEqual([], list(refresh.engine_violations(edge, "workflow-selects-engine")))
        runtime = next(r for r in edge['references'] if r['constant'] == 'Phronomy::Runtime')
        self.assertEqual('Phronomy::WorkflowEngineEnvironment', runtime['owner'])
        receiver = next(r for r in edge['references'] if r['constant'] == 'Phronomy::EventLoopReceiver')
        self.assertEqual('Phronomy::WorkflowEngineReceiver', receiver['owner'])
        signature = next(r for r in edge['rbs_references'] if r['name'] == 'Phronomy::Runtime')
        for key, extra in [
            ('references', dict(runtime, method='build_session')),
            ('references', dict(runtime, owner='Phronomy::WorkflowRunner')),
            ('references', dict(runtime, receiver_method='new')),
            ('references', dict(runtime, singleton=True)),
            ('references', dict(receiver, owner='Phronomy::WorkflowTerminalPolicy')),
            ('references', dict(receiver, constant='Phronomy::UnknownEngineService')),
            ('rbs_references', dict(signature, owner='Phronomy::WorkflowEngineReceiver')),
            ('rbs_references', dict(signature, member='submit')),
            ('rbs_references', dict(signature, member_kind='singleton')),
            ('requires', {'path': 'phronomy/engine/runtime'}),
        ]:
            with self.subTest(extra=extra):
                candidate = deepcopy(edge)
                candidate.setdefault(key, []).append(extra)
                self.assertEqual(1, len(list(refresh.engine_violations(candidate, "workflow-selects-engine"))))

    def test_agent_connections_reject_unreviewed_uses_on_existing_edges(self):
        for source in ['agent/execution', 'agent/tool_execution', 'multi_agent']:
            edge = next(p for p in self.audit['module_pairs'] if
                        p['from'] == 'lib/phronomy/' + source and p['to'] == 'lib/phronomy/engine')
            self.assertEqual([], list(refresh.engine_violations(edge, 'unexpected-use')))
            for key, field in [('references', 'method'), ('rbs_references', 'member')]:
                for ref in edge.get(key, []):
                    with self.subTest(source=source, reference=ref):
                        candidate = deepcopy(edge)
                        candidate[key].append(dict(ref, **{field: 'unexpected'}))
                        self.assertEqual(1, len(list(refresh.engine_violations(candidate, 'unexpected-use'))))

    def test_scope_and_mechanism_interfaces_follow_actual_owners(self):
        refs = self.audit['rbs']['references']
        owners = {
            '_ExecutionScope': 'execution',
            '_TimerQueue': 'engine/concurrency',
            '_EventLoopReceiver': 'engine',
            '_EventLoopChannel': 'engine',
            '_EventLoopReceiverFactory': 'engine',
            'Agent::_Delivery': 'agent/execution',
            'Agent::_ExecutionRecords': 'agent',
            'Agent::_ExecutionOwner': 'agent',
            '_WorkflowDelivery': 'workflow/execution',
            '_WorkflowExecutionEnvironment': 'workflow/execution',
            '_FSMEventSink': 'engine',
            '_TerminalPolicy': 'engine',
        }
        for name, owner in owners.items():
            selected = [r for r in refs if r['name'] == 'Phronomy::' + name]
            self.assertTrue(selected, name)
            self.assertTrue(all(r['to'] == 'lib/phronomy/' + owner for r in selected), name)


if __name__ == '__main__':
    unittest.main()
