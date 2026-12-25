"""Read-only, pinned Muse port inventory. No checkout, fetch, patch or build."""

import argparse
from collections import Counter
from copy import deepcopy
from difflib import SequenceMatcher
import json
from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
BASE = '839b9e5071e91b84b95563f7523abaf88fa12558'
PRODUCT = 'fb5f496e93e1144f9c736f14b3cc8b546705eab2'
RECENT_COUNT = 30
SOURCE = '88d7da505b91eafc2b9d9411274ffa6810fae7f9'
TARGETS = {
    'ChatGPT': 'a1f2a2f13a3d423e0045095f8b959312b6a35e0e',
    'Gemini': '765e81558fd25f6aa3f32d528d849a976649cf1f',
    'Omni': 'a1b821c6336b8b3f78359a366d8d0207f11e3d60',
}
INDEX = ROOT / 'docs/muse-port-index.md'
ETS = 'entry/src/main/ets/'
P0 = set('''14905fc e498dc3 09fef41 c711263 fc3afcf da34303 89cdb18 7c50124 95a7ee5 e9bdc8a
    751df4f a17d546 862ca56 b884a88 9ddadde 40e32c4 62343b5 843da8a 644002e d0676a7 572133b
    87c2174 6810dfc 3964509 037ad18 4538751 07364d7 f36cd95 d9b2e87 9842291 825ff49'''.split())
FOLLOW = {'a680f42', '377f581', 'f4df55f', '6d4291b', '88d7da5'}
LINKED = {'04372cf', '5a187d1', 'fb5f496', '4047837', '9e73acd', '5e10818', '56c0fc7'}
CHAT_PATHS = {
    'web/MuseWebHost': ['pages/Index', 'app/WebHostBridge'],
    'web/MuseWebOverlays': ['pages/Index', 'component/WebOverlayNavigation'],
    'web/WebDownloadService': ['app/WebDownloadService', 'component/DownloadConfirmDialog'],
    'web/WebLifecycle': ['app/WebLifecycle'],
    'web/WebContextMenu': ['component/WebContextMenuState', 'pages/Index'],
    'web/WebEnhancementScripts': ['component/WebInteractionScripts', 'component/WebPerformanceScripts'],
    'web/WebOAuthSheet': ['component/OAuthSheet'],
    'web/WebSheetNavigation': ['component/WebOverlayNavigation'],
    'web/WebImeRecovery': ['pages/Index'],
    'web/HandoffGatePolicy': ['app/AppCoordinator', 'pages/Index'],
}
GEMINI_PATHS = {
    'app/AppCoordinator': ['app/GeminiCoordinator'],
    'web/MuseWebHost': ['web/GeminiWebHost'],
    'web/MuseWebOverlays': ['web/GeminiWebHost', 'web/WebOverlayNavigation'],
    'web/WebImeRecovery': ['web/GeminiWebHost', 'pages/Index'],
    'web/WebSheetNavigation': ['web/WebOverlayNavigation'],
    'web/HandoffGatePolicy': ['app/GeminiCoordinator', 'web/GeminiWebHost'],
}
OMNI_PATHS = {
    **GEMINI_PATHS,
    'web/MuseWebHost': ['web/GeminiWebHost', 'web/OmniWebDeck', 'web/OmniDeckState'],
    'web/WebEnhancementScripts': ['web/WebEnhancementScripts', 'web/MuseScripts', 'web/OmniScripts'],
    'core/notifications/CloudPushService': ['core/notifications/CloudPushStore', 'core/notifications/CloudPushRoutePolicy'],
}
PATHS = {'ChatGPT': CHAT_PATHS, 'Gemini': GEMINI_PATHS, 'Omni': OMNI_PATHS}


def git(repo, *args):
    return subprocess.check_output(['git', '--no-optional-locks', '-C', str(repo), '-c', 'core.quotePath=false', *args])


def tree(repo, revision):
    blobs = {}
    for line in git(repo, 'ls-tree', '-r', '-z', revision).decode().split('\0'):
        if line:
            meta, name = line.split('\t', 1)
            blobs[name] = meta.split()[2]
    return blobs


def history():
    records = []
    log = git(ROOT, 'log', '--topo-order', '--reverse', '--raw', '-c', '--no-renames',
              '--no-abbrev', '--format=@@%H%x09%P%x09%s', BASE + '..' + SOURCE)
    for line in log.decode().splitlines():
        if line.startswith('@@'):
            sha, parents, subject = line[2:].split('\t', 2)
            records.append({'sha': sha, 'parents': parents.split(), 'changes': [],
                            'subject': re.sub(r'https?://\S+', '[endpoint]', subject)})
        elif line.startswith(':'):
            meta, name = line.split('\t', 1)
            parts = meta.split()
            count = len(records[-1]['parents'])
            records[-1]['changes'].append({'file': name, 'op': parts[-1],
                                            'before': parts[count + 1:-2], 'after': parts[-2]})
    return records


def excluded(name):
    return (name.startswith(('cloud/', 'AppScope/', 'docs/')) or name.endswith(('.md', '.so', '.hap', '.p12', '.cer', '.pem'))
            or Path(name).name in {'remote_push.json', 'build-profile.json5', 'AGENTS.md', '.gitignore'})


def priority(record):
    files = [item['file'] for item in record['changes']]
    sha = record['sha'][:7]
    if len(record['parents']) > 1:
        return 'MC' if files else 'M'
    if sha in FOLLOW:
        return 'T0'
    if all(excluded(name) for name in files):
        return 'X'
    if all(name.startswith(('tools/test-', 'entry/src/test/', 'entry/src/ohosTest/', 'docs/')) for name in files):
        return 'T'
    if sha in P0:
        return 'P0'
    if re.search(r'push|notification|notify|pairing', record['subject'], re.I) and sha != '04b6692':
        return 'N'
    if sha in LINKED or any('/proxy/' in name or '/cpp/' in name or name.startswith('tools/mihomo/') for name in files):
        return 'P1'
    return 'P2'


def locations(app, name):
    relative = name.removeprefix(ETS).removesuffix('.ets')
    if name.startswith(ETS) and relative in PATHS[app]:
        return [ETS + part + '.ets' for part in PATHS[app][relative]]
    return [name]


def compare(change, target, final, mapped):
    if excluded(change['file']):
        return 'X'
    if not final:
        return 'Z'
    if mapped:
        return 'R'
    if not target:
        return 'A'
    if target == final:
        return 'S'
    if target == change['after']:
        return 'E'
    if target in change['before']:
        return 'B'
    return 'D'


def line_ranges(repo, source, target):
    before = git(repo, 'cat-file', 'blob', target).splitlines()
    after = git(ROOT, 'cat-file', 'blob', source).splitlines()
    return [list(block) for block in SequenceMatcher(None, before, after).get_opcodes() if block[0] != 'equal']


def populate(records, repos, ranges, revision):
    source = tree(ROOT, revision)
    targets = {app: tree(repo, TARGETS[app]) for app, repo in repos.items()}
    for record in records:
        record['priority'] = priority(record)
        for change in record['changes']:
            name = change['file']
            final = change['final'] = source.get(name)
            change['targets'] = {}
            for app, blobs in targets.items():
                paths = locations(app, name)
                refs = {path: blobs.get(path) for path in paths}
                if paths != [name] and not all(refs.values()):
                    raise ValueError(f'Invalid adapter: {app} {paths}')
                state = compare(change, blobs.get(name), final, paths != [name])
                result = {'state': state, 'files': refs}
                if ranges and state in ('D', 'B', 'E') and name.endswith(('.ets', '.cpp', '.h', '.cjs', '.ts', '.go')):
                    result['ranges'] = line_ranges(repos[app], final, blobs[name])
                change['targets'][app] = result
    return targets


def verify_snapshots(repos):
    for app, repo in {'Muse': ROOT, **repos}.items():
        revision = PRODUCT if app == 'Muse' else TARGETS[app]
        if git(repo, 'rev-parse', 'refs/remotes/origin/main').decode().strip() != revision:
            raise ValueError(f'{app} origin/main moved; review pinned evidence before porting')


def recent_history(records):
    commits = git(ROOT, 'rev-list', f'-{RECENT_COUNT}', PRODUCT).decode().splitlines()
    by_sha = {item['sha']: item for item in records}
    if len(set(commits)) != RECENT_COUNT or not set(commits).issubset(by_sha):
        raise ValueError('recent product commits missing from inventory')
    return [deepcopy(by_sha[sha]) for sha in commits]


def verify_changes(item, current, parents):
    zero = '0' * len(PRODUCT)
    expected = {}
    for name in set(current).union(*parents):
        after = current.get(name, zero)
        before = [parent.get(name, zero) for parent in parents]
        if after not in before:
            op = ''.join('A' if blob == zero else 'D' if after == zero else 'M' for blob in before)
            expected[name] = (op, before, after)
    actual = {change['file']: (change['op'], change['before'], change['after']) for change in item['changes']}
    if expected != actual or len(actual) != len(item['changes']):
        raise ValueError('parent/blob mismatch: ' + item['sha'])


def verify_history(records):
    rows = git(ROOT, 'rev-list', '--topo-order', '--reverse', '--parents', BASE + '..' + SOURCE)
    commits = [line.split() for line in rows.decode().splitlines()]
    if commits != [[item['sha'], *item['parents']] for item in records]:
        raise ValueError('commit inventory or parent order mismatch')
    revisions = {sha for row in commits for sha in row}
    trees = {sha: tree(ROOT, sha) for sha in revisions}
    for item, (sha, *parents) in zip(records, commits):
        verify_changes(item, trees[sha], [trees[parent] for parent in parents])


def snapshot_text(recent):
    files = [change['file'] for item in recent for change in item['changes']]
    refs = ' · '.join(f'{app} `{sha[:7]}`' for app, sha in TARGETS.items())
    return (f'Muse `{PRODUCT[:7]}` 最近 {len(recent)} 条，{len(files)} 条文件记录，{len(set(files))} 个路径。'
            f'目标 origin/main：{refs}。')


def suite_names(document, label):
    rows = re.findall(rf'^ *{re.escape(label)} = (.+)$', document, re.MULTILINE)
    if len(rows) != 1 or not re.fullmatch(r"'[a-z0-9-]+'(?:, *'[a-z0-9-]+')*", rows[0]):
        raise ValueError(f'invalid test list: {label}')
    return re.findall(r"'([a-z0-9-]+)'", rows[0])


def verify_test_plan(inventory, spec, review, targets):
    expected = []
    for item in inventory:
        if item['priority'] != 'T0':
            continue
        change, = item['changes']
        match = re.fullmatch(r'tools/test-([a-z0-9-]+)\.cjs', change['file'])
        if not match or not change['final'] or change['after'] != change['final']:
            raise ValueError('unexpected T0 test blob: ' + item['sha'])
        expected.append((item['sha'][:7], match[1]))
    for name, document in [('spec', spec), ('review', review)]:
        rows = re.findall(r'^\|`([0-9a-f]{7})` `([a-z0-9-]+)`\|', document, re.MULTILINE)
        if rows != expected:
            raise ValueError('T0 commit/test mismatch in ' + name)
    if suite_names(review, '$focus') != [case for _, case in expected]:
        raise ValueError('T0 runner mismatch in review')
    common = suite_names(spec, '$common')
    for app, blobs in targets.items():
        cases = common + suite_names(spec, app)
        if len(common) != 6 or len(cases) != 10 or len(set(cases)) != len(cases):
            raise ValueError(f'expected 6 common and 4 distinct extra tests for {app}')
        for case in cases:
            if f'tools/test-{case}.cjs' not in blobs:
                raise ValueError(f'missing test in pinned {app} tree: {case}')


def read_docs():
    return {name: INDEX.with_name(f'muse-port-{name}.md').read_text(encoding='utf-8')
            for name in ('index', 'spec', 'review')}


def verify_docs(inventory, recent, targets, documents=None):
    if documents is None:
        documents = read_docs()
    if documents['index'] != index_text(inventory, recent):
        raise ValueError('index drift: compare --index output before approval')
    spec, review = documents['spec'], documents['review']
    if any(snapshot_text(recent) not in doc.splitlines() for doc in (spec, review)):
        raise ValueError('snapshot drift in specification or review')
    assignments = spec.partition('## 最近 30 条派发单\n')[2].partition('\n## ')[0]
    assigned = Counter(re.findall(r'`([0-9a-f]{7})`', assignments))
    if assigned != Counter(item['sha'][:7] for item in recent):
        raise ValueError('dispatch coverage drift: assign each recent commit exactly once')
    verify_test_plan(inventory, spec, review, targets)


def check_cli(repos_root):
    command = [sys.executable, '-B', str(Path(__file__).resolve()), '--repos-root', str(repos_root)]
    invalid = 'needs 7-40 lowercase hexadecimal digits'
    outside = 'expected one unique SHA in the pinned range'
    cases = [(['--commit', value], invalid) for value in
             ('', PRODUCT[:6], PRODUCT + '0', PRODUCT[:7].upper(), 'abc123g', ' ' + PRODUCT[:7], PRODUCT[:7] + '\n')]
    cases.extend([(['--ranges'], '--ranges needs --commit'), (['--commit', BASE], outside),
                  (['--recent', '--commit', SOURCE], outside)])
    for arguments, message in cases:
        result = subprocess.run(command + arguments, capture_output=True)
        if result.returncode != 2 or result.stdout or message.encode() not in result.stderr:
            raise AssertionError(f'wrong CLI rejection: {arguments!r}')
    short, full = [json.loads(subprocess.check_output(command + ['--commit', sha])) for sha in (PRODUCT[:7], PRODUCT)]
    if short != full or len(full) != 1 or full[0]['sha'] != PRODUCT:
        raise AssertionError('7/40-digit selectors disagree')
    print(f'PASS {len(cases)} invalid arguments; 7/40-digit selectors agree')


def expect_rejection(message, check, *args):
    try:
        check(*args)
    except ValueError as error:
        if not str(error).startswith(message):
            raise
    else:
        raise AssertionError('accepted mismatch: ' + message)


def check_doc_mutations(inventory, recent, targets, documents):
    snapshot = snapshot_text(recent)
    dispatch = '`825ff49`'
    pairing = '|`a680f42` `wave9-c1-audit-fixes`|'
    cases = [
        ('index', snapshot, '', 'index drift'),
        ('spec', snapshot, '', 'snapshot drift'),
        ('review', snapshot, '', 'snapshot drift'),
        ('spec', dispatch, '', 'dispatch coverage drift'),
        ('spec', dispatch, dispatch * 2, 'dispatch coverage drift'),
        ('spec', pairing, '', 'T0 commit/test mismatch in spec'),
        ('review', pairing, '|`377f581` `wave9-c1-audit-fixes`|', 'T0 commit/test mismatch in review'),
        ('review', "'wave9-c1-audit-fixes','network-handoff'", "'network-handoff','wave9-c1-audit-fixes'",
         'T0 runner mismatch'),
        ('spec', '$common = ', "$common = 'duplicate'\n$common = ", 'invalid test list: $common'),
        ('spec', "'network-direct-authorization',", '', 'expected 6 common and 4 distinct extra tests'),
        ('spec', "'handoff-speed-contract'", "'network-handoff'", 'expected 6 common and 4 distinct extra tests'),
    ]
    for name, original, replacement, message in cases:
        altered = documents[name].replace(original, replacement, 1)
        expect_rejection(message, verify_docs, inventory, recent, targets, {**documents, name: altered})
    for app, blobs in targets.items():
        missing = suite_names(documents['spec'], app)[0]
        altered = blobs.copy()
        del altered[f'tools/test-{missing}.cjs']
        expect_rejection(f'missing test in pinned {app} tree: {missing}', verify_docs,
                         inventory, recent, {**targets, app: altered}, documents)
    verify_docs(inventory, recent, targets, documents)
    print(f'PASS {len(cases) + len(targets)} in-memory document and target mismatches')


def check_history_mutations(inventory, recent):
    recent_shas = {item['sha'] for item in recent}
    merge = next(item for item in inventory if item['sha'] not in recent_shas and
                 len(item['parents']) == 2 and item['changes'])
    altered = deepcopy(inventory)
    altered[inventory.index(merge)]['parents'].reverse()
    expect_rejection('commit inventory or parent order mismatch', verify_history, altered)
    current = tree(ROOT, merge['sha'])
    parents = [tree(ROOT, parent) for parent in merge['parents']]
    changes = merge['changes']
    first = changes[0]
    cases = [changes[1:], changes + [first], [{**first, 'op': 'M'}, *changes[1:]],
             [{**first, 'before': first['before'][::-1]}, *changes[1:]],
             [{**first, 'after': first['before'][0]}, *changes[1:]]]
    for modified in cases:
        expect_rejection('parent/blob mismatch: ' + merge['sha'], verify_changes,
                         {**merge, 'changes': modified}, current, parents)
    verify_changes(merge, current, parents)
    print(f'PASS {len(cases) + 1} older merge mismatches ({merge["sha"][:7]})')


def index_text(records, recent, focused=False):
    lines = ['# Muse 逐提交移植索引', '', snapshot_text(recent), '',
             '基准、状态码、适配文件和验收步骤见 [执行规格](muse-port-spec.md)。', '']
    if focused:
        lines.extend(['## 产品最近 30 条（git log -30 顺序，最终版为产品快照）', ''])
    else:
        lines.extend(['## 产品最近 30 条（不含本地提交）', '',
                      '运行 `python -B tools/muse_port_matrix.py --recent --index` 查看产品快照的三仓状态。', ''])
        for priority_name in sorted({priority(item) for item in recent}):
            group = [item['sha'][:7] for item in recent if priority(item) == priority_name]
            if group:
                lines.append(f'- {priority_name}（{len(group)}）：' + '、'.join(f'`{sha}`' for sha in group))
        lines.extend(['', f'## 历史 {len(records)} 条（含原五条 T0，最终版 `{SOURCE[:7]}`）', ''])
    lines.extend(['|Muse|优先级|ChatGPT|Gemini|Omni|主题|', '|---|---|---|---|---|---|'])
    for record in records:
        states = [''.join(sorted({item['targets'][app]['state'] for item in record['changes']})) or '-'
                  for app in TARGETS]
        title = record['subject'].replace('|', '/').replace('`', '') if len(record['parents']) == 1 else '合并复核'
        lines.append('|{}|{}|{}|{}|'.format(record['sha'][:7], record['priority'], '|'.join(states), title))
    return '\n'.join(lines) + '\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repos-root', type=Path, default=Path('F:/xiangmu'))
    parser.add_argument('--recent', action='store_true', help='only the last 30 origin/main commits, without local tests')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--commit', help='unique Muse SHA prefix (7-40 hex digits); show file and target blobs')
    mode.add_argument('--json', action='store_true', help='all records with exact paths and blob identifiers')
    mode.add_argument('--index', action='store_true', help='print the Markdown inventory')
    mode.add_argument('--self-test', action='store_true', help='audit and test invalid arguments and in-memory mismatches')
    parser.add_argument('--ranges', action='store_true', help='with --commit: target to Muse final, zero-based half-open')
    args = parser.parse_args()
    if args.commit is not None and not re.fullmatch(r'[0-9a-f]{7,40}', args.commit):
        parser.error('--commit needs 7-40 lowercase hexadecimal digits')
    if args.ranges and not args.commit:
        parser.error('--ranges needs --commit')
    if args.self_test and args.recent:
        parser.error('--self-test requires the full history view')
    repos = {app: args.repos_root / ('ArkWeb-' + app) for app in TARGETS}
    verify_snapshots(repos)
    inventory = history()
    recent = recent_history(inventory)
    records = recent if args.recent else inventory
    if args.commit:
        records = [item for item in records if item['sha'].startswith(args.commit)]
        if len(records) != 1:
            parser.error('expected one unique SHA in the pinned range')
    targets = populate(records, repos, args.ranges, PRODUCT if args.recent else SOURCE)
    if args.commit or args.json:
        print(json.dumps(records, indent=2, ensure_ascii=False))
    elif args.index:
        print(index_text(records, recent, args.recent), end='')
    else:
        verify_history(inventory)
        overlay = git(ROOT, 'rev-list', PRODUCT + '..' + SOURCE).decode().splitlines()
        if len(overlay) != len(FOLLOW) or {sha[:7] for sha in overlay} != FOLLOW:
            raise ValueError('unexpected local test overlay')
        if not (P0 | LINKED | FOLLOW).issubset({item['sha'][:7] for item in inventory}):
            raise ValueError('unknown priority override')
        if args.recent:
            populate(inventory, repos, False, SOURCE)
        documents = read_docs()
        verify_docs(inventory, recent, targets, documents)
        if args.self_test:
            check_cli(args.repos_root)
            check_doc_mutations(inventory, recent, targets, documents)
            check_history_mutations(inventory, recent)
        print('Verified parent trees and blobs:', len(inventory), 'commits,',
              sum(len(item['changes']) for item in inventory), 'file occurrences')
        print(snapshot_text(recent))
        print(len(records), 'commits', dict(Counter(item['priority'] for item in records)))
        for app, repo in repos.items():
            states = Counter(change['targets'][app]['state'] for item in records for change in item['changes'])
            print(app, 'file occurrences', dict(states))
            if git(repo, 'rev-parse', 'HEAD').decode().strip() != TARGETS[app]:
                print(f'{app} checkout differs from origin/main; do not port against the checkout')


if __name__ == '__main__':
    sys.stdout.reconfigure(encoding='utf-8')
    main()
