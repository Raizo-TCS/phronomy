"""Check Engine connections by operation, including references inside one directory."""

EXECUTION = 'lib/phronomy/workflow/execution'
ENVIRONMENT = 'Phronomy::WorkflowEngineEnvironment'
RECEIVER = 'Phronomy::WorkflowEngineReceiver'
COMPILER = 'Phronomy::WorkflowPhaseMachineBuilder'
POLICY = 'Phronomy::WorkflowTerminalPolicy'

# A declaration does not select an implementation. The builder selects one
# environment, which in turn builds the compiler and the terminal policy.
LOCAL_USES = {
    'WorkflowEngineEnvironment': {('Phronomy::Workflow::Builder', 'build', 'new')},
    'WorkflowPhaseMachineBuilder': {(ENVIRONMENT, 'compile_transitions', 'new')},
    'WorkflowTerminalPolicy': {(ENVIRONMENT, 'build_session', 'new')},
    'WorkflowTaskSession': {(ENVIRONMENT, 'build_session', None)},
    'WorkflowEngineReceiver': {(ENVIRONMENT, 'receiver', 'fetch_or_register'),
                               (ENVIRONMENT, 'existing_receiver', 'find')},
}

# Owner, instance method, resolved constant, operation on that constant.
RUBY_USES = {
    (ENVIRONMENT, None, 'Phronomy::EventLoopSessions', 'mixin'),
    (ENVIRONMENT, 'initialize', 'Phronomy::Runtime', 'instance'),
    (ENVIRONMENT, 'initialize', 'Phronomy::EventLoopReceiver::Registry', 'new'),
    (ENVIRONMENT, 'initialize', 'Phronomy::RuntimeExecutionBackend', 'new'),
    (ENVIRONMENT, 'build_session', 'Phronomy::FSMSession', 'reference'),
    (RECEIVER, None, 'Phronomy::EventLoopReceiver', 'inheritance'),
    ('Phronomy::WorkflowTaskSession', None, 'Phronomy::FSMSession', 'inheritance'),
    (POLICY, 'decision_for', 'Phronomy::TerminalDecision', 'new'),
    *((COMPILER, method, 'Phronomy::FSMProtocol::FINISH', 'reference')
      for method in ('build', 'convert_transition', 'public_destination')),
}

RBS_USES = {
    (RECEIVER, None, 'Phronomy::EventLoopReceiver', 'inheritance'),
    (ENVIRONMENT, 'initialize', 'Phronomy::Runtime', 'type'),
    (ENVIRONMENT, 'initialize', 'Phronomy::EventLoopReceiver::Registry', 'type'),
    (POLICY, 'start', 'Phronomy::_FSMEventSink', 'type'),
    (POLICY, 'handles?', 'Phronomy::Event', 'type'),
    (POLICY, 'decision_for', 'Phronomy::Event', 'type'),
    (POLICY, 'decision_for', 'Phronomy::TerminalDecision', 'type'),
}


AGENT = 'Phronomy::Agent::EngineEnvironment'
TEAM = 'Phronomy::MultiAgent::EngineEnvironment'
ENGINE = 'lib/phronomy/engine'
CLIENT = 'lib/phronomy/llm_adapter/async'
AGENT_EXECUTION = 'lib/phronomy/agent/execution'
TOOL_EXECUTION = 'lib/phronomy/agent/tool_execution'
COORDINATION = 'lib/phronomy/multi_agent'


def runtime_uses(owner, check):
    return {
        (owner, 'self.existing', 'Phronomy::Runtime', '__default_if_initialized'),
        (owner, 'initialize', 'Phronomy::Runtime', 'instance'),
        (owner, 'initialize', 'Phronomy::RuntimeExecutionBackend', 'new'),
        (owner, check, 'Phronomy::Runtime', '__default_if_initialized'),
    }


def session_uses(builder):
    return {('Phronomy::Agent::' + builder, 'self.build', 'Phronomy::FSMSession' + suffix, 'new')
            for suffix in ('', '::EventSink')}


# Each entry constrains both sides of an edge, including singleton methods.
CONNECTIONS = {
    (EXECUTION, ENGINE): (RUBY_USES, RBS_USES),
    (AGENT_EXECUTION, ENGINE): (
        runtime_uses(AGENT, 'assert_custody_query_available!') | session_uses('EngineSessionBuilder') | {
            (AGENT, None, 'Phronomy::EventLoopSessions', 'mixin'),
            (AGENT, 'initialize', 'Phronomy::EventLoopReceiver::Registry', 'new'),
            (AGENT, 'submit', 'Phronomy::RuntimeExecutionBackend::ON_FULL', 'key'),
            ('Phronomy::Agent::AgentTerminalPolicy', 'deliver', 'Phronomy::TerminalDecision', 'new'),
            ('Phronomy::Agent::EngineReceiver', None, 'Phronomy::EventLoopReceiver', 'inheritance'),
        }, {
            (AGENT, 'initialize', 'Phronomy::Runtime', 'type'),
            (AGENT, 'initialize', 'Phronomy::EventLoopReceiver::Registry', 'type'),
            ('Phronomy::Agent::EngineReceiver', None, 'Phronomy::EventLoopReceiver', 'inheritance'),
        }),
    (TOOL_EXECUTION, ENGINE): (session_uses('ToolSessionBuilder'), set()),
    (COORDINATION, ENGINE): (runtime_uses(TEAM, 'current?'), {(TEAM, 'initialize', 'Phronomy::Runtime', 'type')}),
    (AGENT_EXECUTION, CLIENT): ({(AGENT, 'build_llm_client', 'Phronomy::LLMAdapter::AsyncClient', 'new')}, set()),
}


def engine_violations(pair, kind):
    """Keep the measured edge. Every use on it needs its own evidence."""
    edge = (pair['from'], pair['to'])
    ruby, rbs = pair.get('references', []), pair.get('rbs_references', [])
    if edge not in CONNECTIONS or not (ruby or rbs) or pair.get('requires'):
        yield {'kind': kind, 'pair': edge}
        return
    allowed_ruby, allowed_rbs = CONNECTIONS[edge]
    for ref in ruby:
        operation = ref.get('syntax')
        if operation in ('call', 'construction'):
            operation = ref.get('receiver_method')
        method = ref.get('method')
        if ref.get('singleton'):
            method = 'self.' + str(method)
        if (ref.get('owner'), method, ref.get('constant'), operation) not in allowed_ruby:
            yield {'kind': kind, 'pair': edge, 'reference': ref}
    for ref in rbs:
        use = (ref.get('owner'), ref.get('member'), ref.get('name'), ref.get('category'))
        if use not in allowed_rbs or ref.get('member_kind') != ('instance' if ref.get('member') else None):
            yield {'kind': kind, 'pair': edge, 'reference': ref}


def enclosing_operation(node):
    names = []
    method = None
    while node:
        if node.type in ('class', 'module'):
            names.append(node.child_by_field_name('name').text.decode())
        elif node.type == 'singleton_class':
            method = 'self.' + str(method)
        elif node.type in ('method', 'singleton_method'):
            method = node.child_by_field_name('name').text.decode()
            if node.type == 'singleton_method':
                method = 'self.' + method
        node = node.parent
    return '::'.join(reversed(names)).removeprefix('::'), method


BASE = 'Phronomy::Agent::Base'
COORDINATOR = 'Phronomy::MultiAgent::TeamCoordinator'
AGENT_USES = {
    'EngineSessionBuilder': {(AGENT, 'build_agent_session', 'build')},
    'ToolSessionBuilder': {(AGENT, 'build_tool_session', 'build')},
    'PhaseMachineBuilder': {('Phronomy::Agent::' + builder, 'self.build', 'new')
                            for builder in ('EngineSessionBuilder', 'ToolSessionBuilder')},
    'ToolInvocationSessionBuilder': set(),
    'EngineEnvironment': {
        (BASE, 'initialize', 'current'), (BASE, '__execution_environment', 'current'),
        (BASE, 'self.load', 'current'), (BASE, 'self.get', 'existing'),
        (BASE, 'self.live_for_execution', 'existing'), (BASE, 'self.reconcile_identity', 'existing'),
        ('Phronomy::Agent::Scope', 'self.open', 'current'),
        ('Phronomy::MultiAgent::SubagentHistoryRelease', 'call', 'current'),
    },
    'TeamEnvironment': {
        (COORDINATOR, 'self.construct', 'current'), (COORDINATOR, 'self.get', 'existing'),
        ('Phronomy::MultiAgent::HandoffRunner', 'initialize', 'current'),
        ('Phronomy::MultiAgent::HandoffHistoryRelease', 'call', 'current'),
    },
}


def misplaced_agent_selection(node, path, text):
    domain = 'MultiAgent' if path.startswith(COORDINATION + '/') else 'Agent'
    return misplaced_selection(node, path, text, domain)


def misplaced_selection(node, path, text, domain='Workflow'):
    """Catch local construction and literal loads even without a cross-module edge."""
    if node.type == 'call':
        method = text(node.child_by_field_name('method'))
        args = node.child_by_field_name('arguments')
        if method in ('require', 'require_relative') and args and 'state_machines' in text(args):
            values = args.named_children
            compiler = {'Agent': AGENT_EXECUTION + '/phase_machine_builder.rb',
                        'Workflow': EXECUTION + '/workflow_phase_machine_builder.rb'}
            return not (path == compiler.get(domain)
                        and node.parent.type == 'program' and method == 'require'
                        and len(values) == 1 and text(values[0]) in ('"state_machines"', "'state_machines'"))
    if node.type not in ('constant', 'scope_resolution') or node.parent.type == 'scope_resolution':
        return False
    parent = node.parent
    if parent.type in ('class', 'module') and parent.child_by_field_name('name') == node:
        return False
    name = text(node).removeprefix('::').removeprefix('Phronomy::')
    if domain == 'Workflow':
        local, engine = LOCAL_USES, RUBY_USES
    else:
        local = AGENT_USES
        if name == 'MultiAgent::EngineEnvironment' or (domain == 'MultiAgent' and name == 'EngineEnvironment'):
            name = 'TeamEnvironment'
        else:
            name = name.removeprefix('Agent::')
        engine = CONNECTIONS[(COORDINATION if domain == 'MultiAgent' else AGENT_EXECUTION, ENGINE)][0]
        if path.startswith(TOOL_EXECUTION + '/'):
            engine = CONNECTIONS[(TOOL_EXECUTION, ENGINE)][0]
    if name not in local and name not in ('Runtime', 'EventLoop', 'Event', 'FSMSession', 'FSMSession::EventSink'):
        return False
    owner, method = enclosing_operation(node)
    if parent.type == 'call' and parent.child_by_field_name('receiver') == node:
        call = text(parent.child_by_field_name('method'))
    elif parent.type == 'superclass' and domain == 'Workflow' and name == 'FSMSession':
        return False  # Inheritance is checked against the resolved graph edge.
    elif parent.type == 'argument_list' and parent.parent.type == 'call' and name == 'WorkflowEngineReceiver':
        call = text(parent.parent.child_by_field_name('method'))
    elif parent.type == 'conditional' and name in ('WorkflowTaskSession', 'FSMSession') and domain == 'Workflow':
        call = 'reference' if name == 'FSMSession' else None
    else:
        return True
    if name in local:
        return (owner, method, call) not in local[name]
    return (owner, method, 'Phronomy::' + name, call) not in engine
