"""Read-only, pinned Muse port inventory. No checkout, fetch, patch or build."""

import argparse
from collections import Counter
from difflib import SequenceMatcher
import json
from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
BASE = '839b9e5071e91b84b95563f7523abaf88fa12558'
SOURCE = '88d7da505b91eafc2b9d9411274ffa6810fae7f9'
TARGETS = {
    'ChatGPT': 'a1f2a2f13a3d423e0045095f8b959312b6a35e0e',
    'Gemini': '765e81558fd25f6aa3f32d528d849a976649cf1f',
    'Omni': 'f227ece1198777a91d77dd5a7e71dcc569a20cbe',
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


def populate(records, repos, ranges):
    source = tree(ROOT, SOURCE)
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


def index_text(records):
    lines = ['# Muse 逐提交移植索引', '', '基准、状态码、适配文件和验收步骤见 [执行规格](muse-port-spec.md)。', '',
             '|Muse|优先级|ChatGPT|Gemini|Omni|主题|', '|---|---|---|---|---|---|']
    for record in records:
        states = [''.join(sorted({item['targets'][app]['state'] for item in record['changes']})) or '-'
                  for app in TARGETS]
        title = record['subject'].replace('|', '/').replace('`', '') if len(record['parents']) == 1 else '合并复核'
        lines.append('|{}|{}|{}|{}|'.format(record['sha'][:7], record['priority'], '|'.join(states), title))
    return '\n'.join(lines) + '\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--repos-root', type=Path, default=Path('F:/xiangmu'))
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--commit', help='unique Muse SHA prefix (7+ digits); show file and target blobs')
    mode.add_argument('--json', action='store_true', help='all records with exact paths and blob identifiers')
    mode.add_argument('--index', action='store_true', help='print the Markdown inventory')
    parser.add_argument('--ranges', action='store_true', help='with --commit: target to Muse final, zero-based half-open')
    args = parser.parse_args()
    if args.ranges and not args.commit:
        parser.error('--ranges needs --commit')
    repos = {app: args.repos_root / ('ArkWeb-' + app) for app in TARGETS}
    records = history()
    if args.commit:
        records = [item for item in records if item['sha'].startswith(args.commit)]
        if len(args.commit) < 7 or len(records) != 1:
            parser.error('expected one unique SHA in the pinned range')
    populate(records, repos, args.ranges)
    if args.commit or args.json:
        print(json.dumps(records, indent=2, ensure_ascii=False))
    elif args.index:
        print(index_text(records), end='')
    else:
        expected = set(git(ROOT, 'rev-list', BASE + '..' + SOURCE).decode().splitlines())
        if len(records) != len(expected) or {item['sha'] for item in records} != expected:
            raise ValueError('commit inventory incomplete')
        if not (P0 | LINKED | FOLLOW).issubset({item['sha'][:7] for item in records}):
            raise ValueError('unknown priority override')
        for item in records:
            if any(len(change['before']) != len(item['parents']) for change in item['changes']):
                raise ValueError('incomplete parent comparison: ' + item['sha'])
        if INDEX.read_text(encoding='utf-8') != index_text(records):
            raise ValueError('index drift: compare --index output before approval')
        print(len(records), 'commits', dict(Counter(item['priority'] for item in records)))
        for app, repo in repos.items():
            states = Counter(change['targets'][app]['state'] for item in records for change in item['changes'])
            print(app, 'file occurrences', dict(states))
            if git(repo, 'rev-parse', 'HEAD').decode().strip() != TARGETS[app]:
                raise ValueError(f'{app} HEAD moved; review pinned evidence before porting')


if __name__ == '__main__':
    sys.stdout.reconfigure(encoding='utf-8')
    main()
