// Checks that the site is deployed only after the tests pass, by reading the
// parsed GitHub Actions workflows.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

const _testPath = '.github/workflows/test.yml';
const _deployPath = '.github/workflows/deploy.yml';
const _testCall = './.github/workflows/test.yml';

YamlMap _load(String path) {
  final file = File(path);
  if (!file.existsSync()) fail('Missing workflow file: $path');
  final doc = loadYaml(file.readAsStringSync());
  if (doc is! YamlMap) fail('$path is not a YAML mapping');
  return doc;
}

/// A mutable deep copy, so a test can edit a workflow in memory.
dynamic _copy(dynamic node) {
  if (node is Map) {
    return <String, dynamic>{
      for (final e in node.entries) '${e.key}': _copy(e.value),
    };
  }
  if (node is List) return node.map(_copy).toList();
  return node;
}

Map _job(Map workflow, String name) {
  final jobs = workflow['jobs'];
  if (jobs is! Map || jobs[name] is! Map) fail('Missing job "$name"');
  return jobs[name] as Map;
}

List<String> _needs(Map job) {
  final needs = job['needs'];
  if (needs == null) return [];
  if (needs is String) return [needs];
  return [for (final n in needs as List) n as String];
}

/// Whether [from] needs [target], directly or transitively.
bool _dependsOn(Map workflow, String from, String target) {
  final seen = <String>{};
  final queue = _needs(_job(workflow, from));
  while (queue.isNotEmpty) {
    final name = queue.removeLast();
    if (name == target) return true;
    if (seen.add(name)) queue.addAll(_needs(_job(workflow, name)));
  }
  return false;
}

String _testJobName(Map deploy) {
  final jobs = deploy['jobs'];
  if (jobs is! Map) fail('$_deployPath has no jobs');
  final names = [
    for (final e in jobs.entries)
      if (e.value is Map && (e.value as Map)['uses'] == _testCall)
        e.key as String,
  ];
  if (names.length != 1) {
    fail('Expected one job in $_deployPath using $_testCall, got $names');
  }
  return names.single;
}

List<Map> _steps(Map job) {
  final steps = job['steps'];
  if (steps is! List) fail('Job has no steps');
  return steps.cast<Map>();
}

/// Every step of every job in [workflow].
List<Map> _allSteps(Map workflow) => [
      for (final job in (workflow['jobs'] as Map).values)
        if ((job as Map)['steps'] != null) ..._steps(job),
    ];

int _indexWhere(List<Map> steps, String what, bool Function(Map) match) {
  final i = steps.indexWhere(match);
  if (i < 0) fail('No step found: $what');
  return i;
}

/// All keys and scalar values, so comments are not searched.
Iterable<String> _strings(dynamic node) sync* {
  if (node is Map) {
    for (final e in node.entries) {
      yield '${e.key}';
      yield* _strings(e.value);
    }
  } else if (node is List) {
    for (final item in node) {
      yield* _strings(item);
    }
  } else if (node != null) {
    yield '$node';
  }
}

void main() {
  group('deploy.yml waits for the tests', () {
    test('deploy depends on the test workflow', () {
      final deploy = _load(_deployPath);
      expect(_dependsOn(deploy, 'deploy', _testJobName(deploy)), isTrue,
          reason: 'deploy must need the test job, directly or through others');
    });

    test('build depends on the test workflow', () {
      final deploy = _load(_deployPath);
      expect(_dependsOn(deploy, 'build', _testJobName(deploy)), isTrue,
          reason: 'build must need the test job');
    });

    test('the dependency check notices a removed "needs" on build', () {
      final deploy = _copy(_load(_deployPath)) as Map;
      final testJob = _testJobName(deploy);
      _job(deploy, 'build').remove('needs');
      expect(_dependsOn(deploy, 'build', testJob), isFalse);
      expect(_dependsOn(deploy, 'deploy', testJob), isFalse);
    });

    test('the calling job has a read-only token', () {
      final deploy = _load(_deployPath);
      expect(_job(deploy, _testJobName(deploy))['permissions'],
          {'contents': 'read'});
    });
  });

  group('test.yml', () {
    test('runs on pull requests to main and when called, nothing else', () {
      final on = _load(_testPath)['on'];
      expect(on, isA<Map>());
      expect((on as Map).keys.toSet(), {'pull_request', 'workflow_call'});
      expect(on['pull_request'], {
        'branches': ['main'],
      });
    });

    test('has a read-only token', () {
      final workflow = _load(_testPath);
      expect(workflow['permissions'], {'contents': 'read'});
      for (final job in (workflow['jobs'] as Map).values) {
        final permissions = (job as Map)['permissions'];
        if (permissions == null) continue;
        expect(permissions, isNot('write-all'));
        if (permissions is Map) {
          expect(permissions.values, isNot(contains('write')));
        }
      }
    });

    test('runs the Flutter tests, then the signaling tests', () {
      final steps = _allSteps(_load(_testPath));
      final flutter = _indexWhere(steps, 'flutter test',
          (s) => '${s['run']}'.trim() == 'flutter test');
      final node = _indexWhere(steps, 'node --test signaling/*.test.js',
          (s) => '${s['run']}'.trim() == 'node --test signaling/*.test.js');
      expect(node, greaterThan(flutter));
      expect('${steps[node]['if']}',
          contains("hashFiles('signaling/*.test.js') != ''"));
      expect(steps[flutter]['if'], isNull);
    });

    test('sets everything up before flutter test', () {
      final steps = _allSteps(_load(_testPath));
      int uses(String action) => _indexWhere(
          steps, action, (s) => '${s['uses']}'.startsWith('$action@'));
      int run(String command) => _indexWhere(
          steps, command, (s) => '${s['run']}'.trim() == command);

      final checkout = uses('actions/checkout');
      final node = uses('actions/setup-node');
      final flutter = uses('subosito/flutter-action');
      final pubGet = run('flutter pub get');
      final flutterTest = run('flutter test');

      for (final before in [checkout, node, flutter, pubGet]) {
        expect(before, lessThan(flutterTest));
      }
      expect(checkout, lessThan(node));
      expect(checkout, lessThan(flutter));
      expect(flutter, lessThan(pubGet));
    });

    test('does not build or deploy the site', () {
      final strings = _strings(_load(_testPath)).join('\n');
      for (final banned in [
        'flutter build',
        'upload-pages-artifact',
        'deploy-pages',
      ]) {
        expect(strings, isNot(contains(banned)));
      }
    });

    test('has no concurrency block', () {
      final workflow = _load(_testPath);
      expect(workflow.containsKey('concurrency'), isFalse);
      for (final job in (workflow['jobs'] as Map).values) {
        expect((job as Map).containsKey('concurrency'), isFalse);
      }
    });
  });

  test('neither workflow can get past a failed test', () {
    for (final path in [_testPath, _deployPath]) {
      final strings = _strings(_load(path)).join('\n');
      for (final banned in [
        'continue-on-error',
        'always()',
        'failure()',
        'cancelled()',
        'pull_request_target',
      ]) {
        expect(strings, isNot(contains(banned)), reason: path);
      }
      expect(strings, isNot(matches(RegExp(r'\|\|\s*true'))), reason: path);
    }
  });

  group('deploy.yml otherwise behaves as before', () {
    test('triggers, permissions and concurrency', () {
      final deploy = _load(_deployPath);
      expect(deploy['on'], {
        'push': {
          'branches': ['main'],
        },
        'workflow_dispatch': null,
      });
      expect(deploy['permissions'],
          {'contents': 'read', 'pages': 'write', 'id-token': 'write'});
      expect(deploy['concurrency'],
          {'group': 'pages', 'cancel-in-progress': false});
      expect((deploy['jobs'] as Map).keys.toSet(), {'test', 'build', 'deploy'});
    });

    test('build job', () {
      final build = _job(_load(_deployPath), 'build');
      expect(build['runs-on'], 'ubuntu-latest');
      expect(build['if'], isNull);
      expect(_steps(build), [
        {'uses': 'actions/checkout@v4'},
        {
          'uses': 'subosito/flutter-action@v2',
          'with': {'channel': 'stable', 'cache': true},
        },
        {'name': 'Get dependencies', 'run': 'flutter pub get'},
        {
          'name': 'Build web',
          'run': r'flutter build web --release --base-href '
              r'"/${{ github.event.repository.name }}/"',
        },
        {
          'name': 'Upload artifact',
          'uses': 'actions/upload-pages-artifact@v3',
          'with': {'path': 'build/web'},
        },
      ]);
    });

    test('deploy job', () {
      final job = _job(_load(_deployPath), 'deploy');
      expect(_needs(job), ['build']);
      expect(job['if'], isNull);
      expect(job['runs-on'], 'ubuntu-latest');
      expect(job['environment'], {
        'name': 'github-pages',
        'url': r'${{ steps.deployment.outputs.page_url }}',
      });
      expect(_steps(job), [
        {
          'name': 'Deploy to GitHub Pages',
          'id': 'deployment',
          'uses': 'actions/deploy-pages@v4',
        },
      ]);
    });
  });

  group('documentation', () {
    String flat(String path) =>
        File(path).readAsStringSync().replaceAll(RegExp(r'\s+'), ' ');

    test('README names this test and says when the tests run', () {
      final readme = flat('README.md');
      expect(readme, contains('`test/deploy_workflow_test.dart`'));
      expect(readme,
          contains('run on pull requests to `main` and before each deploy'));
    });

    test('signaling README says the site deploys once the tests pass', () {
      final readme = flat('signaling/README.md');
      expect(
          readme,
          contains('A push to `main` deploys the site automatically once the '
              'tests pass'));
      expect(readme, contains('worker first'));
      expect(readme, contains('wrangler deploy'));
    });
  });
}
