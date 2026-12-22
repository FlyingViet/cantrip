import Foundation
import XCTest
@testable import Cantrip

/// A stand-in for the `claude` CLI on the real stream-json protocol. It counts cost and tokens as
/// CLI 2.1.354 does (checked against the real one): the session's total grows over a process, is saved
/// when the process exits by itself or is asked to, and is where a process that resumes it starts.
final class ScriptedClaude {
    /// One message's answer. `results` are the turn's costs (more than one: background work woke it).
    struct Turn: Codable {
        var costs: [Double] = [0.01]
        var context = 40_000
        /// Claude compacts the conversation before it answers.
        var compacts = false
        /// The process dies without saving its total once the turn is over.
        var killedAfter = false
        /// The CLI has no saved session to resume: it fails to start once.
        var sessionGone = false
        /// `/clear`: a new session in the same process.
        var clears = false
    }

    let folder: URL
    private var restore: [() -> Void] = []

    init(_ turns: [Turn], savedTotal: Double? = nil) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("scripted-claude-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(turns).write(to: folder.appendingPathComponent("turns.json"))
        if let savedTotal {
            try JSONSerialization.data(withJSONObject: ["cost": savedTotal, "tokens": 9_000_000])
                .write(to: folder.appendingPathComponent("saved-session-1.json"))
        }
        let script = folder.appendingPathComponent("claude")
        try Data(Self.source.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        set(\.claudePath, script.path)
        set(\.backend, .claudeCode)
        set(\.attachScreen, false)
        set(\.shareLocation, false)
        set(\.shareCalendar, false)
        set(\.fileRAGEnabled, false)
        set(\.voiceMode, false)
        set(\.memoryEnabled, false)
    }

    func set<Value>(_ path: ReferenceWritableKeyPath<AppSettings, Value>, _ value: Value) {
        let settings = AppSettings.shared
        let old = settings[keyPath: path]
        restore.append { settings[keyPath: path] = old }
        settings[keyPath: path] = value
    }

    func finish() {
        restore.reversed().forEach { $0() }
        restore = []
        try? FileManager.default.removeItem(at: folder)
    }

    private func lines(_ name: String) -> [[String: Any]] {
        ((try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    /// The messages Claude received, with the session each reached.
    var messages: [(session: String, text: String)] {
        lines("messages.jsonl").map { ($0["session"] as? String ?? "", $0["text"] as? String ?? "") }
    }

    /// What Cantrip gave Claude back right after each compaction.
    var restored: [String] { lines("restored.jsonl").map { $0["text"] as? String ?? "" } }
    var starts: Int { lines("starts.jsonl").count }

    private static let source = #"""
    #!/usr/bin/env python3
    import json, os, signal, sys

    here = os.path.dirname(os.path.abspath(__file__))
    turns = json.load(open(os.path.join(here, 'turns.json')))

    def note(name, value):
        with open(os.path.join(here, name), 'a') as f:
            f.write(json.dumps(value) + '\n')

    def count(name):
        try:
            return len(open(os.path.join(here, name)).readlines())
        except OSError:
            return 0

    def saved(session):
        return os.path.join(here, 'saved-%s.json' % session)

    def emit(**event):
        print(json.dumps(event), flush=True)

    session = sys.argv[sys.argv.index('--resume') + 1] if '--resume' in sys.argv else None
    note('starts.jsonl', {'resume': session})
    at = count('messages.jsonl')
    if session and at < len(turns) and turns[at]['sessionGone'] and count('gone.jsonl') == 0:
        note('gone.jsonl', {})
        emit(type='result', subtype='error_during_execution', is_error=True, num_turns=0, session_id=session, total_cost_usd=0,
             errors=['No conversation found with session ID: ' + session], startup_failure_reason='resume_target_not_found')
        sys.stderr.write('No conversation found with session ID: ' + session + '\n')
        sys.exit(1)
    total = {'cost': 0.0, 'tokens': 0}

    def new_session():
        note('sessions.jsonl', {})
        return 'session-%d' % count('sessions.jsonl')

    if session is None:
        session = new_session()
    elif os.path.exists(saved(session)):
        total = json.load(open(saved(session)))

    def save(*_):
        with open(saved(session), 'w') as f:
            json.dump(total, f)
        os._exit(0)

    signal.signal(signal.SIGTERM, save)
    compact_hooks = []

    def restore_after_compaction():
        text = ''
        for hook in compact_hooks:
            emit(type='control_request', request_id='hook-' + hook, request={
                'subtype': 'hook_callback', 'callback_id': hook,
                'input': {'hook_event_name': 'SessionStart', 'source': 'compact', 'session_id': session}})
            answer = json.loads(sys.stdin.readline())['response']['response']
            part = answer.get('hookSpecificOutput', {}).get('additionalContext', '')
            text += part if len(part) <= 10000 else part[:2000]  # the CLI moves longer ones to a file
        note('restored.jsonl', {'text': text})

    while True:
        line = sys.stdin.readline()
        if not line:
            break
        message = json.loads(line)
        if message.get('type') == 'control_request':
            for matcher in message['request'].get('hooks', {}).get('SessionStart', []):
                if matcher.get('matcher') == 'compact':
                    compact_hooks += matcher['hookCallbackIds']
        if message.get('type') != 'user':
            continue
        turn = turns[min(count('messages.jsonl'), len(turns) - 1)]
        note('messages.jsonl', {'session': session, 'text': message['message']['content']})
        if turn['clears']:
            session, total = new_session(), {'cost': 0.0, 'tokens': 0}
        for index, cost in enumerate(turn['costs']):
            if index:
                emit(type='system', subtype='background_tasks_changed', session_id=session, tasks=[])
            emit(type='system', subtype='init', session_id=session, model='claude-opus-5-5')
            if turn['compacts']:
                emit(type='system', subtype='status', status='compacting', session_id=session)
                restore_after_compaction()
                emit(type='system', subtype='compact_boundary', session_id=session, compact_metadata={'trigger': 'auto'})
            usage = {'input_tokens': 2, 'cache_creation_input_tokens': 100, 'cache_read_input_tokens': turn['context'] - 102,
                     'output_tokens': 5}
            emit(type='assistant', session_id=session, message={
                'id': 'm-%d-%d' % (count('messages.jsonl'), index), 'content': [{'type': 'text', 'text': 'ok'}], 'usage': usage})
            emit(type='stream_event', session_id=session,
                 event={'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': 'ok'}})
            total = {'cost': total['cost'] + cost, 'tokens': total['tokens'] + sum(usage.values())}
            if index + 1 < len(turn['costs']):
                emit(type='system', subtype='task_started', session_id=session, task_id='t', tool_use_id='c', is_backgrounded=True)
                emit(type='system', subtype='background_tasks_changed', session_id=session,
                     tasks=[{'task_id': 't', 'task_type': 'shell', 'description': 'watch'}])
            emit(type='result', subtype='success', is_error=False, result='ok', num_turns=1, session_id=session,
                 total_cost_usd=total['cost'], usage=usage, modelUsage={'claude-opus-5-5': {
                     'inputTokens': total['tokens'], 'cacheReadInputTokens': 0, 'cacheCreationInputTokens': 0,
                     'outputTokens': 0, 'contextWindow': 1000000}})
        if turn['killedAfter']:
            os.kill(os.getpid(), signal.SIGKILL)
    save()
    """#
}
